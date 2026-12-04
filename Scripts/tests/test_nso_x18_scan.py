import importlib.util
from pathlib import Path
import struct
import subprocess
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location('x18_scan', ROOT / 'Scripts/scan-nso-x18.py')
SCAN = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(SCAN)


class X18ScanTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temp = tempfile.TemporaryDirectory()
        cls.decoder = Path(cls.temp.name) / 'decode'
        subprocess.run(['clang', '-std=c11', '-O2', '-Wall', '-Wextra', '-Werror',
                        str(ROOT / 'Scripts/nso-x18-decode.c'), '-lcapstone', '-o', str(cls.decoder)], check=True)

    @classmethod
    def tearDownClass(cls):
        cls.temp.cleanup()

    def module(self, words):
        text = struct.pack('<' + 'I' * (len(words) + 2), 0x14000002, 0x1000, *words)
        ro = b'MOD0' + struct.pack('<I', 0xAA0003F2) + bytes(20)
        data = struct.pack('<I', 0xAA0003F2)
        header = bytearray(256)
        header[:4] = b'NSO0'
        offset = 256
        for i, content in enumerate((text, ro, data)):
            struct.pack_into('<III', header, 0x10 + i * 16, offset, i * 4096, len(content))
            offset += len(content)
        path = Path(self.temp.name) / 'module'
        path.write_bytes(header + text + ro + data)
        return path

    def run_scan(self, words):
        with patch.object(SCAN.nso_code, 'fde_ranges', return_value=[(8, 8 + 4 * len(words))]):
            return SCAN.scan(self.module(words), self.decoder)

    def test_counts_ordinary_operands_not_data_or_system_registers(self):
        result = self.run_scan([0xAA0003F2, 0x8B120000, 0xF9400240, 0xA9404800, 0xD61F0240, 0xD53BD052])
        self.assertEqual(result['ordinary_x18_sites'], 5)
        self.assertEqual(result['fde_x18_sites'], 5)
        self.assertEqual(result['system_x18_sites'], 1)
        self.assertEqual(result['decision'], 'REFUSE')

    def test_immediate_bits_and_vector_registers_are_not_x18(self):
        result = self.run_scan([0x14000012, 0x52800250, 0x3DC00012, 0xAD404800])
        self.assertEqual(result['ordinary_x18_sites'], 0)
        self.assertEqual(result['decision'], 'REFUSE_UNPROVEN')

    def test_candidate_decode_failure_cannot_pass(self):
        result = self.run_scan([0xFFFFFFF2])
        self.assertGreater(result['undecodable_words'], 0)
        self.assertTrue(result['decision'].startswith('REFUSE'))

    def test_mod0_must_be_bounded(self):
        path = self.module([0xD503201F])
        raw = bytearray(path.read_bytes())
        struct.pack_into('<I', raw, 260, 0xFFFFFFFC)
        path.write_bytes(raw)
        with self.assertRaises(ValueError):
            SCAN.scan(path, self.decoder)

    def test_decoder_failure_cannot_pass(self):
        with patch.object(SCAN.nso_code, 'fde_ranges', return_value=[]):
            with self.assertRaises(subprocess.CalledProcessError):
                SCAN.scan(self.module([0xD503201F]), Path('/bin/false'))


if __name__ == '__main__':
    unittest.main()
