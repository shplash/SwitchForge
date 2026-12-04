import hashlib
from pathlib import Path
import struct
import subprocess
import sys
import tempfile

from fixtures import FUNCTIONS, empty_module, main_module


SITES = [0x14, 0x100, 0x120, 0x140, 0x144, 0x148, 0x180, 0x184, 0x188,
         0x1c0, 0x1c4, 0x200, 0x204, 0x240, 0x248, 0x24c, 0x280, 0x284,
         0x288, 0x304, 0x308, 0x340, 0x344, 0x3c0, 0x3c4, 0x400, 0x404,
         0x440, 0x444, 0x480, 0x484, 0x4c0, 0x4c4, 0x4c8, 0x500, 0x504]


def word(data, at):
    return struct.unpack_from('<I', data, at)[0]


def check_original(data, count, eh, cie):
    assert data[:4] == b'NSO0' and word(data, 0xc) == 0x38
    image = data[0x100:]
    for index in range(3):
        offset, memory, size = struct.unpack_from('<III', data, 0x10 + index * 16)
        assert offset == 0x100 + memory
        assert hashlib.sha256(data[offset:offset + size]).digest() == data[0xa0 + index * 32:0xc0 + index * 32]
    assert image[eh:eh + 4] == bytes((1, 0x1b, 3, 0x3b))
    assert word(image, eh + 8) == count
    assert image[cie + 8:cie + 17] == b'\x01zR\0\x04\x78\x1e\x01\x1b'
    for index in range(count):
        start, fde = struct.unpack_from('<ii', image, eh + 12 + index * 8)
        start, fde = start + eh, fde + eh
        length, back, pc, size = struct.unpack_from('<IIiI', image, fde)
        assert length == 16 and fde + 4 - back == cie
        assert fde + 8 + pc == start and size > 0
        if eh == 0x5000:
            assert size == len(FUNCTIONS[start]) * 4
            assert list(struct.unpack_from('<' + 'I' * len(FUNCTIONS[start]), image, start)) == FUNCTIONS[start]


def main():
    cli = Path(sys.argv[1]).resolve()
    originals = {'rtld': empty_module(), 'main': main_module()}
    check_original(originals['rtld'], 1, 0x3800, 0x3a00)
    check_original(originals['main'], len(FUNCTIONS), 0x5000, 0x5200)
    with tempfile.TemporaryDirectory(prefix='sf-x18-execution-') as temporary:
        root = Path(temporary)
        for name, data in originals.items():
            source, output = root / (name + '.nso'), root / name
            source.write_bytes(data)
            subprocess.run([str(cli), str(source), str(output), name], check=True, timeout=60)
            patched = (output / (name + '.patched.bin')).read_bytes()
            gates = (output / (name + '.gates.tsv')).read_text().splitlines()
            sites_file = output / (name + '.sites.tsv')
            sites = sites_file.read_text().splitlines() if sites_file.exists() else []
            metadata = dict(line[2:].split('\t') for line in (output / (name + '.fixups.tsv')).read_text().splitlines())
            assert int(metadata['PATCH_OFF'], 0) == 0x20000
            assert int(metadata['KEY_PAGE_OFF'], 0) == 0x10000
            assert metadata['BUILD_ID'] == ('22' if name == 'rtld' else '11') * 16
            if name == 'rtld':
                assert len(patched) == 0x20000 and not gates and not sites
                assert word(patched, 0x100) == 0x528a34e0
                continue
            assert 0x20000 < len(patched) <= 0x24000
            assert gates[:3] == ['0x20020\tsvc\t64\t0x8', '0x20048\tcntpct\t20\t0xc', '0x20070\tcntvct\t18\t0x10']
            assert len(gates) == 4
            spin = gates[3].split('\t')
            assert spin[1:] == ['spin', '0', '0x580']
            spin_sites = [row.split('\t') for row in sites if row.split('\t')[1] == 'S']
            assert len(spin_sites) == 1 and spin_sites[0][0] == '0x580'
            assert 0x584 in {int(value, 0) for value in spin_sites[0][2:]}
            assert {int(row.split('\t')[0], 0) for row in sites} == set(SITES + [8, 12, 16, 0x580])
            for at in SITES + [8, 12, 16]:
                instruction = word(patched, at)
                assert instruction >> 26 == 5
                displacement = instruction & 0x3ffffff
                if displacement & 0x2000000:
                    displacement -= 0x4000000
                assert 0x20000 <= at + displacement * 4 < len(patched)
            assert word(patched, 0x4008) == 0x4124 and word(patched, 0x400c) == 0xb124
            assert patched[0x8123] == 0x5a and not any(patched[0x8124:0xc000])
    print('PASS: original NSO hashes, FDE ranges, native identities/geometry, 36 x18/TLS/CTR rewrites and four production gates including SPIN; native execution requires signed ARM64 macOS CI')


if __name__ == '__main__':
    main()
