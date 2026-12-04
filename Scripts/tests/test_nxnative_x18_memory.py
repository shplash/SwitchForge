import ast
import hashlib
import importlib.util
import os
from pathlib import Path
import re
import stat
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

import capstone

ROOT = Path(__file__).resolve().parents[2]
HELPER = ROOT / 'Scripts/patch-nxnative-x18.py'
SPEC = importlib.util.spec_from_file_location('nxnative_x18_patch', HELPER)
PATCH = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(PATCH)
TAIL = b'        a = last + 4 if last + 4 >= end else last + 8\n    return out\n'
ORIGINAL = b'def x18_words(lo, hi):\n' + PATCH.ORIGINAL_SCAN + TAIL
MODIFIED = b'def x18_words(lo, hi):\n' + PATCH.PATCHED_SCAN + TAIL
INVALID = 0xFFFFFFFF
WORDS = [0xAA1203F3 if i % 2 == 0 else 0x91000252 for i in range(6000)]
for index in [0, 1, 4095, 4096, 5999, *range(257, len(WORDS), 257)]:
    WORDS[index] = INVALID
IMAGE = bytearray(struct.pack('<' + 'I' * len(WORDS), *WORDS))


class LimitedDecoder:
    def __init__(self, limit=None, error=capstone.CS_ERR_MEM):
        self.decoder = capstone.Cs(capstone.CS_ARCH_ARM64, capstone.CS_MODE_ARM)
        self.limit = limit
        self.error = error
        self.requests = []
        self.successes = []
        self.views = []

    def disasm_lite(self, code, offset):
        self.requests.append((offset, len(code)))
        self.views.append(isinstance(code, memoryview))
        if self.limit is not None and len(code) > self.limit:
            raise capstone.CsError(self.error)
        self.successes.append(len(code))
        return self.decoder.disasm_lite(code, offset)


def scanner(source, decoder, image=IMAGE):
    environment = {'IMG': image, 'md_lite': decoder,
                   'R18': re.compile(r'\b[xw]18\b'), 'capstone': capstone}
    exec(compile(ast.parse(source), str(HELPER), 'exec'), environment)
    return environment['x18_words']


class ScannerTests(unittest.TestCase):
    def test_capstone_major_version(self):
        self.assertEqual(capstone.cs_version()[0], 5)

    def test_unlimited_matches_original_and_known_sites(self):
        expected = {4 * i for i, word in enumerate(WORDS) if word != INVALID}
        self.assertEqual(scanner(ORIGINAL, LimitedDecoder())(0, len(IMAGE)), expected)
        self.assertEqual(scanner(MODIFIED, LimitedDecoder())(0, len(IMAGE)), expected)

    def test_retry_preserves_sites_across_invalid_chunk_boundaries(self):
        decoder = LimitedDecoder(0x400)
        result = scanner(MODIFIED, decoder)(0, len(IMAGE))
        self.assertEqual(result, scanner(ORIGINAL, LimitedDecoder())(0, len(IMAGE)))
        self.assertEqual(max(decoder.successes), 0x400)
        self.assertEqual(max(size for _, size in decoder.requests), 0x4000)
        self.assertTrue(all(decoder.views))

    def test_retry_can_reach_one_instruction(self):
        decoder = LimitedDecoder(4)
        image = IMAGE[:128]
        self.assertEqual(scanner(MODIFIED, decoder, image)(0, len(image)),
                         scanner(ORIGINAL, LimitedDecoder(), image)(0, len(image)))
        self.assertEqual(max(decoder.successes), 4)

    def test_terminal_failure_is_addressed_chained_and_bounded(self):
        decoder = LimitedDecoder(0)
        with self.assertRaisesRegex(RuntimeError, r'\[0x40, 0x44\)') as raised:
            scanner(MODIFIED, decoder)(0x40, 0x4040)
        self.assertIsInstance(raised.exception.__cause__, capstone.CsError)
        self.assertEqual(raised.exception.__cause__.errno, capstone.CS_ERR_MEM)
        self.assertEqual(len(decoder.requests), 13)
        self.assertEqual(decoder.requests[-1], (0x40, 4))

    def test_other_capstone_errors_are_not_retried_or_skipped(self):
        decoder = LimitedDecoder(0, capstone.CS_ERR_MODE)
        with self.assertRaises(capstone.CsError) as raised:
            scanner(MODIFIED, decoder)(0, 128)
        self.assertEqual(raised.exception.errno, capstone.CS_ERR_MODE)
        self.assertIsNone(raised.exception.__cause__)
        self.assertEqual(len(decoder.requests), 1)

    def test_retry_resets_last_after_partial_iterator_failure(self):
        class PartialDecoder(LimitedDecoder):
            def __init__(self):
                super().__init__()
                self.attempt = 0

            def disasm_lite(self, code, offset):
                self.attempt += 1
                if self.attempt == 1:
                    yield (124, 4, 'mov', 'x18, x0')
                    raise capstone.CsError(capstone.CS_ERR_MEM)
                if self.attempt == 2:
                    return
                yield from super().disasm_lite(code, offset)

        image = bytearray(struct.pack('<32I', INVALID, *([0xAA1203F3] * 31)))
        result = scanner(MODIFIED, PartialDecoder(), image)(0, len(image))
        self.assertEqual(result, scanner(ORIGINAL, LimitedDecoder(), image)(0, len(image)))
        self.assertEqual(result, set(range(4, 128, 4)))

    def test_nonzero_range_keeps_addresses(self):
        decoder = LimitedDecoder(0x100)
        result = scanner(MODIFIED, decoder)(0x100, 0x1400)
        self.assertEqual(result, scanner(ORIGINAL, LimitedDecoder())(0x100, 0x1400))
        self.assertTrue(all(0x100 <= address < 0x1400 for address in result))

    def test_empty_range_does_not_decode(self):
        decoder = LimitedDecoder(0)
        self.assertEqual(scanner(MODIFIED, decoder)(128, 128), set())
        self.assertEqual(decoder.requests, [])


class MaterialisationTests(unittest.TestCase):
    def setUp(self):
        self.hashes = patch.multiple(
            PATCH,
            ORIGINAL_SHA256=hashlib.sha256(ORIGINAL).hexdigest(),
            PATCHED_SHA256=hashlib.sha256(MODIFIED).hexdigest())
        self.hashes.start()
        self.addCleanup(self.hashes.stop)
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.source = Path(self.temp.name) / 'patch_nso.py'
        self.source.write_bytes(ORIGINAL)

    def test_exact_transformation(self):
        self.assertEqual(PATCH.patched_source(ORIGINAL), MODIFIED)

    def test_atomic_apply_preserves_mode_and_is_idempotent(self):
        self.source.chmod(0o640)
        self.assertTrue(PATCH.apply_patch(self.source))
        self.assertEqual(self.source.read_bytes(), MODIFIED)
        self.assertEqual(stat.S_IMODE(self.source.stat().st_mode), 0o640)
        self.assertFalse(PATCH.apply_patch(self.source))
        self.assertEqual(list(self.source.parent.iterdir()), [self.source])

    def test_unknown_source_fails_without_mutation(self):
        self.source.write_bytes(ORIGINAL + b'\n')
        before = self.source.read_bytes()
        with self.assertRaisesRegex(ValueError, 'unsupported patch_nso.py SHA-256'):
            PATCH.apply_patch(self.source)
        self.assertEqual(self.source.read_bytes(), before)

    def test_unknown_revision_fails_without_mutation(self):
        with self.assertRaisesRegex(ValueError, 'unsupported nxnative revision'):
            PATCH.apply_patch(self.source, 'unknown')
        self.assertEqual(self.source.read_bytes(), ORIGINAL)

    def test_duplicate_scanner_is_rejected(self):
        source = ORIGINAL + ORIGINAL
        with patch.object(PATCH, 'ORIGINAL_SHA256', hashlib.sha256(source).hexdigest()):
            with self.assertRaisesRegex(ValueError, 'exactly one original'):
                PATCH.patched_source(source)

    def test_missing_scanner_is_rejected(self):
        source = b'pass\n'
        with patch.object(PATCH, 'ORIGINAL_SHA256', hashlib.sha256(source).hexdigest()):
            with self.assertRaisesRegex(ValueError, 'exactly one original'):
                PATCH.patched_source(source)

    def test_output_hash_mismatch_fails_without_mutation(self):
        with patch.object(PATCH, 'PATCHED_SHA256', 'invalid'):
            with self.assertRaisesRegex(ValueError, 'SHA-256 does not match'):
                PATCH.apply_patch(self.source)
        self.assertEqual(self.source.read_bytes(), ORIGINAL)

    def test_known_legacy_source_is_upgraded_and_idempotent(self):
        source = b'def x18_words(lo, hi):\n' + PATCH.LEGACY_SCAN + TAIL
        with patch.multiple(PATCH, LEGACY_SHA256=hashlib.sha256(source).hexdigest(),
                            MIGRATED_SHA256=hashlib.sha256(MODIFIED).hexdigest()):
            updated = PATCH.patched_source(source)
            self.assertEqual(updated, MODIFIED)
            self.assertEqual(PATCH.patched_source(updated), updated)

    def test_cli_rejects_unknown_source(self):
        result = subprocess.run([sys.executable, '-B', str(HELPER), str(self.source)],
                                capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('unsupported patch_nso.py SHA-256', result.stderr)
        self.assertEqual(self.source.read_bytes(), ORIGINAL)

    def test_materialisation_calls_tracked_helper(self):
        source = (ROOT / 'Scripts/vendor-nxnative.sh').read_text()
        self.assertIn('python3 Scripts/patch-nxnative-x18.py "$dest/dm/tools/patch_nso.py" --revision "$rev"', source)


class PinnedSourceTests(unittest.TestCase):
    def test_helper_revision_matches_repository_pin(self):
        self.assertEqual(PATCH.PINNED_REVISION, (ROOT / 'Vendor/NXNNATIVE_REVISION').read_text().strip())

    def test_complete_pinned_source_and_idempotence(self):
        self.assertTrue(os.environ.get('NXNATIVE_X18_SOURCE'), 'NXNATIVE_X18_SOURCE must name the pristine pinned patch_nso.py')
        source = Path(os.environ['NXNATIVE_X18_SOURCE']).read_bytes()
        self.assertEqual(hashlib.sha256(source).hexdigest(), PATCH.ORIGINAL_SHA256)
        updated = PATCH.patched_source(source)
        self.assertEqual(hashlib.sha256(updated).hexdigest(), PATCH.PATCHED_SHA256)
        self.assertEqual(PATCH.patched_source(updated), updated)
        old = ast.parse(source)
        new = ast.parse(updated)
        old_function = next(n for n in old.body if isinstance(n, ast.FunctionDef) and n.name == 'x18_words')
        new_function = next(n for n in new.body if isinstance(n, ast.FunctionDef) and n.name == 'x18_words')
        old.body.remove(old_function)
        new.body.remove(new_function)
        self.assertEqual(ast.dump(old), ast.dump(new))
        self.assertEqual(ast.get_docstring(old_function), ast.get_docstring(new_function))


if __name__ == '__main__':
    suite = unittest.defaultTestLoader.loadTestsFromModule(sys.modules[__name__])
    if suite.countTestCases() == 0:
        raise SystemExit('no nxnative x18 memory tests discovered')
    result = unittest.TextTestRunner(verbosity=2).run(suite)
    raise SystemExit(0 if result.wasSuccessful() else 1)
