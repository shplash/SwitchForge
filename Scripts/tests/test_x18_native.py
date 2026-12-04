import hashlib
import importlib.util
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
REVISION = 'a2b819fd787a7370776edce5936e6a9577961150'
IBUILDER_REVISION = '5b8d815c0b4accc63c4591e141caa2b667b31421'
NOP, RET = 0xd503201f, 0xd65f03c0
PAGE = 0x4000


def synthetic(functions, table=None, bss=PAGE):
    functions = dict(functions)
    end = max(start + 4 * len(words) for start, words in functions.items())
    functions[end] = [RET]
    image = bytearray(3 * PAGE)
    image[:PAGE] = struct.pack('<I', NOP) * (PAGE // 4)
    struct.pack_into('<II', image, 0, 0x14000040, 0x4020)
    image[0x4020:0x4024] = b'MOD0'
    struct.pack_into('<5i', image, 0x4024, 0x4100 - 0x4020,
                     len(image) - 0x4020, len(image) + bss - 0x4020,
                     0x5000 - 0x4020, 0x500c + len(functions) * 8 - 0x4020)
    image[0x5000:0x5004] = bytes((1, 0x1b, 3, 0x3b))
    struct.pack_into('<iI', image, 0x5004, 0x5200 - 0x5004, len(functions))
    struct.pack_into('<II', image, 0x5200, 16, 0)
    image[0x5208:0x5211] = b'\x01zR\0\x04\x78\x1e\x01\x1b'
    for index, (start, words) in enumerate(sorted(functions.items())):
        if start < 0x100 or start + len(words) * 4 > PAGE:
            raise ValueError('synthetic functions must fit in the aligned text segment')
        struct.pack_into('<' + 'I' * len(words), image, start, *words)
        fde = 0x5240 + 24 * index
        struct.pack_into('<ii', image, 0x500c + 8 * index, start - 0x5000, fde - 0x5000)
        struct.pack_into('<IIiI', image, fde, 16, fde + 4 - 0x5200,
                         start - fde - 8, 4 * len(words))
    if table:
        address, values = table
        for index, value in enumerate(values):
            struct.pack_into('<i', image, address + index * 4, value - address)
    header = bytearray(0x100)
    header[:4] = b'NSO0'
    header[0x40:0x60] = bytes(range(0x20))
    struct.pack_into('<I', header, 0xc, 0x38)
    struct.pack_into('<I', header, 0x3c, bss)
    for index in range(3):
        start = index * PAGE
        struct.pack_into('<III', header, 0x10 + index * 16, 0x100 + start, start, PAGE)
        header[0xa0 + index * 32:0xc0 + index * 32] = hashlib.sha256(image[start:start + PAGE]).digest()
    return header + image


def environment():
    result = {key: os.environ[key] for key in ('PATH', 'HOME', 'TMPDIR', 'LANG', 'LC_ALL') if key in os.environ}
    result.update(DM_REWRITE_J='1', PYTHONNOUSERSITE='1', PYTHONDONTWRITEBYTECODE='1')
    return result


def number(value):
    try:
        return int(value, 0)
    except ValueError:
        return value


def fixups(contents):
    metadata, rows = {}, []
    for line in contents.decode().splitlines():
        if line.startswith('# '):
            key, value = line[2:].split('\t', 1)
            if key in metadata:
                raise ValueError(f'duplicate fixup metadata {key}')
            metadata[key] = value if key == 'BUILD_ID' else number(value)
        elif line.strip():
            rows.append(tuple(number(value) for value in line.split('\t')))
    return metadata, rows


def gates(contents):
    result = []
    for line in contents.decode().splitlines():
        address, kind, argument, original = line.split('\t')
        result.append((int(address, 0), kind, int(argument, 0), int(original, 0)))
    return result


class NativeProducerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        executable = os.environ.get('SF_X18_CLI')
        if not executable:
            raise RuntimeError('SF_X18_CLI is required; set it to a built sf-x18-producer executable (no tests are skipped)')
        cls.cli = Path(executable).expanduser().resolve()
        if not cls.cli.is_file() or not os.access(cls.cli, os.X_OK):
            raise RuntimeError(f'SF_X18_CLI is not an executable file: {cls.cli}')
        cls.vendor = Path(os.environ.get('SF_X18_ORACLE', ROOT / 'Vendor/NxNative')).expanduser().resolve()
        cls.tools = cls.vendor / 'dm/tools'
        for path in (cls.vendor / 'REVISION', cls.tools / 'patch_nso.py', cls.tools / 'nso.py', cls.tools / 'nso_asm.py'):
            if not path.is_file():
                raise RuntimeError(f'missing pinned Python oracle: {path}; materialize it with Scripts/check-x18-oracle.sh or set SF_X18_ORACLE (no skip)')
        if (cls.vendor / 'REVISION').read_text().strip() != REVISION:
            raise RuntimeError(f'SF_X18_ORACLE must contain NxNative revision {REVISION}')
        spec = importlib.util.spec_from_file_location('x18_native_patch', ROOT / 'Scripts/patch-nxnative-x18.py')
        helper = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(helper)
        if helper.PINNED_REVISION != REVISION or (ROOT / 'Vendor/NXNNATIVE_REVISION').read_text().strip() != REVISION:
            raise RuntimeError('native oracle revision does not match the tracked NxNative pin')
        source = (cls.tools / 'patch_nso.py').read_bytes()
        if hashlib.sha256(source).hexdigest() not in (helper.PATCHED_SHA256, helper.MIGRATED_SHA256):
            raise RuntimeError('pinned patch_nso.py SHA-256 mismatch; apply Scripts/patch-nxnative-x18.py to the pristine pinned oracle')
        spec = importlib.util.spec_from_file_location('x18_native_nso_asm', cls.tools / 'nso_asm.py')
        cls.asm = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(cls.asm)

    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.source = self.root / 'main.nso'
        self.native = self.root / 'native'
        self.oracle = self.root / 'oracle'

    def invoke(self, command):
        try:
            return subprocess.run([str(arg) for arg in command], env=environment(), cwd=self.root,
                                  capture_output=True, text=True, timeout=60)
        except subprocess.TimeoutExpired as error:
            self.fail(f'producer exceeded 60 seconds: {command}\n{error.stdout}\n{error.stderr}')

    def native_run(self, module='main'):
        return self.invoke([self.cli, self.source, self.native, module])

    def oracle_run(self):
        return self.invoke([sys.executable, '-B', self.tools / 'patch_nso.py', self.source, self.oracle, 'main'])

    def require_success(self, result, label):
        self.assertEqual(result.returncode, 0, f'{label} failed ({result.returncode})\n{result.stdout[-8000:]}\n{result.stderr[-8000:]}')

    def artifact(self, directory, suffix):
        path = directory / f'main.{suffix}'
        self.assertTrue(path.is_file(), f'missing producer artifact: {path}')
        return path.read_bytes()

    def compare(self, functions, **kwargs):
        self.source.write_bytes(synthetic(functions, **kwargs))
        self.require_success(self.oracle_run(), 'pinned Python oracle')
        self.require_success(self.native_run(), 'native producer')
        expected = self.artifact(self.oracle, 'patched.bin')
        actual = self.artifact(self.native, 'patched.bin')
        self.assertEqual(len(actual), len(expected), 'native/oracle image lengths differ')
        if actual != expected:
            offset = next(index for index, pair in enumerate(zip(actual, expected)) if pair[0] != pair[1])
            self.fail(f'native/oracle code differs at file offset {offset:#x}: native={actual[offset:offset + 16].hex()} oracle={expected[offset:offset + 16].hex()}')
        self.assertEqual(fixups(self.artifact(self.native, 'fixups.tsv')), fixups(self.artifact(self.oracle, 'fixups.tsv')))
        self.assertEqual(gates(self.artifact(self.native, 'gates.tsv')), gates(self.artifact(self.oracle, 'gates.tsv')))
        layout, _ = fixups(self.artifact(self.native, 'fixups.tsv'))
        self.assertEqual((layout['TEXT_END'], layout['RO_OFF'], layout['DATA_OFF']), (PAGE, PAGE, 2 * PAGE))
        self.assertEqual([layout[f'KEY_{key}_IDX'] for key in ('K18', 'KTLS', 'KTLR', 'KGATE')], [0, 1, 2, 3])
        return actual

    def assert_sites(self, expected):
        rows = self.artifact(self.native, 'sites.tsv').decode().splitlines()
        for row in expected:
            self.assertIn(row, rows)

    def refused(self, image, pattern, allow_oracle_match=False):
        self.source.write_bytes(image)
        for label, result, output in (('oracle', self.oracle_run(), self.oracle),
                                      ('native', self.native_run(), self.native)):
            with self.subTest(producer=label):
                self.assertGreater(result.returncode, 0, f'{label} unexpectedly accepted invalid input')
                self.assertRegex(result.stdout + result.stderr, pattern)
                if label == 'oracle' and allow_oracle_match and output.exists():
                    self.assertEqual(sorted(path.name for path in output.iterdir()), ['main.match.tsv'])
                    self.assertTrue((output / 'main.match.tsv').read_text().startswith('# main '))
                else:
                    self.assertFalse(output.exists(), f'{label} published output after refusal')
        expected = ['main.nso', 'oracle'] if allow_oracle_match and self.oracle.exists() else ['main.nso']
        self.assertEqual(sorted(path.name for path in self.root.iterdir()), expected)

    def test_cli_version_is_the_pinned_native_abi(self):
        result = self.invoke([self.cli, '--version'])
        self.require_success(result, 'native version')
        self.assertEqual(result.stdout.strip(), f'switchforge-x18 ABI 1; iBuilder {IBUILDER_REVISION}')

    def test_ordinary_x18_and_w18_reads_and_writes(self):
        actual = self.compare({0x100: [0x52800032, 0x11000652, 0xaa1203f3, 0x91000652, RET]})
        self.assert_sites([f'{at:#x}\tx18' for at in range(0x100, 0x110, 4)])
        for at in range(0x100, 0x110, 4):
            self.assertEqual(struct.unpack_from('<I', actual, at)[0] >> 26, 5)

    def test_mrs_x18_tls_tlr_ctr_and_counter_svc_gates(self):
        self.compare({0x100: [0xd53bd052, 0xd51bd052, 0xd53bd072, 0xd53b0032,
                              0xd53be032, 0xd53be041, 0xd4000421, RET]})
        rows = gates(self.artifact(self.native, 'gates.tsv'))
        self.assertEqual([(kind, argument, original) for _, kind, argument, original in rows],
                         [('cntpct', 18, 0x110), ('cntvct', 1, 0x114), ('svc', 33, 0x118)])

    def test_blr_x18_conditions_adr_and_adrp(self):
        self.compare({0x100: [0xb4000052, 0x36000052, 0x10000012,
                              self.asm.ADRP(18, 0x10c, 0x6240), 0xd63f0240, RET]})
        self.assert_sites([f'{at:#x}\tx18' for at in range(0x100, 0x114, 4)])

    def test_exclusive_atomic_window_is_rewritten_as_one_region(self):
        self.compare({0x100: [0x885f7c12, 0x88017c12, RET]})
        self.assert_sites(['0x100\tW\t0x108'])

    def test_indirect_x18_tail_call(self):
        self.compare({0x100: [0xf9400012, 0xd61f0240]})
        self.assert_sites(['0x100\tx18', '0x104\tx18'])

    def table_fixture(self):
        table = 0x6240
        words = [self.asm.ADRP(11, 0x100, table), self.asm.ADDI(11, 11, table & 0xfff),
                 0xb940000f, 0x120005ed, 0x371000ef, 0xb8ad796d,
                 self.asm.ADDR(18, 13, 11), self.asm.BR(18), RET, RET, RET, RET, RET]
        return words, (table, [0x100, 0x120, 0x124, 0x128])

    def test_offset_table_jump_targets(self):
        words, table = self.table_fixture()
        self.compare({0x100: words}, table=table)
        self.assert_sites(['0x11c\tT\t0x100 0x120 0x124 0x128'])

    def test_offset_table_external_entry_is_refused_without_output(self):
        words, table = self.table_fixture()
        self.refused(synthetic({0x100: words, 0x200: [self.asm.B(0x200, 0x110), RET]}, table=table),
                     r'(?i)(jump|entry|table|target)', allow_oracle_match=True)

    def test_unproven_x18_jump_is_refused_without_output(self):
        self.refused(synthetic({0x100: [0xd61f0240, RET]}), r'(?i)(jump|unprov|indirect|tail)',
                     allow_oracle_match=True)

    def test_no_rewrite_keeps_empty_gate_table(self):
        self.compare({0x100: [NOP, RET]})
        self.assertEqual(self.artifact(self.native, 'gates.tsv'), b'')

    def test_bad_nso_hash_truncation_magic_and_overlap_publish_nothing(self):
        good = synthetic({0x100: [0x52800032, RET]})
        corrupt = bytearray(good)
        corrupt[-1] ^= 1
        overlap = bytearray(good)
        struct.pack_into('<I', overlap, 0x24, 0)
        for name, image in (('hash', corrupt), ('truncated', good[:-1]),
                            ('magic', b'NOPE' + good[4:]), ('overlap', overlap)):
            with self.subTest(input=name):
                self.refused(image, r'(?i)(NSO|segment|SHA|hash|magic|overlap|damaged|short)')

    def test_native_cli_preserves_existing_output(self):
        self.source.write_bytes(synthetic({0x100: [0x52800032, RET]}))
        self.native.mkdir()
        sentinel = self.native / 'sentinel'
        sentinel.write_text('preserve')
        result = self.native_run()
        self.assertGreater(result.returncode, 0)
        self.assertIn('already exists', result.stderr)
        self.assertEqual(sentinel.read_text(), 'preserve')
        self.assertEqual(list(self.native.iterdir()), [sentinel])
        self.assertFalse(list(self.root.glob('.sf-x18-*')))

    def test_native_cli_rejects_oversized_sparse_input_without_reading_it(self):
        with self.source.open('wb') as stream:
            stream.write(b'NSO0')
            stream.truncate(512 * 1024 * 1024 + 1)
        result = self.native_run()
        self.assertGreater(result.returncode, 0)
        self.assertIn('512 MiB', result.stderr)
        self.assertFalse(self.native.exists())
        self.assertEqual(sorted(path.name for path in self.root.iterdir()), ['main.nso'])

    def test_native_cli_rejects_module_paths_without_output(self):
        self.source.write_bytes(synthetic({0x100: [RET]}))
        result = self.native_run('../escape')
        self.assertGreater(result.returncode, 0)
        self.assertIn('module name', result.stderr)
        self.assertFalse(self.native.exists())
        self.assertEqual(sorted(path.name for path in self.root.iterdir()), ['main.nso'])


if __name__ == '__main__':
    unittest.main(verbosity=2)
