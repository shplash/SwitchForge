import hashlib
from pathlib import Path
import struct
import sys


NOP, RET = 0xd503201f, 0xd65f03c0
FUNCTIONS = {
    0x10: [0xd53be052, 0xaa1203e0, RET],
    0x100: [0xaa1203e0, RET],
    0x120: [0xaa0003f2, RET],
    0x140: [0xaa0003f2, 0x91000652, 0xaa1203e0, RET],
    0x180: [0xaa0003f2, 0x2a1203f2, 0xaa1203e0, RET],
    0x1c0: [0xaa0003f2, 0xf8408640, RET],
    0x200: [0xaa0003f2, 0xf8408e40, RET],
    0x240: [0xaa0003f2, 0xd28ac682, 0xf8008e42, 0xaa1203e0, RET],
    0x280: [0xaa0003f2, 0xb4000092, 0x36000072, 0xd2800020, RET, 0xd2800000, RET],
    0x300: [0xa9bf7bfd, 0xaa0003f2, 0xd63f0240, 0xa8c17bfd, RET],
    0x340: [0xf9400012, 0xd61f0240],
    0x348: [RET],
    0x380: [0xd2800e20, RET],
    0x3c0: [0x10fffe12, 0xaa1203e0, RET],
    0x400: [0x90000052, 0xaa1203e0, RET],
    0x440: [0xd53bd052, 0xaa1203e0, RET],
    0x480: [0xd53bd072, 0xaa1203e0, RET],
    0x4c0: [0xaa0003f2, 0xd51bd052, 0xd53bd040, RET],
    0x500: [0xd53b0032, 0xaa1203e0, RET],
    0x540: [RET],
    0x560: [0xd29bd5b3, 0x9e670008, 0xeb00001f, RET],
    0x570: [RET],
    0x580: [0xb9400008, 0x34ffffe8, 0x2a0803e0, RET],
}


def put(image, at, *words):
    struct.pack_into('<' + 'I' * len(words), image, at, *words)


def nso(image, offsets, sizes, identity, bss):
    header = bytearray(0x100)
    header[:4] = b'NSO0'
    put(header, 0xc, 0x38)
    put(header, 0x3c, bss)
    header[0x40:0x60] = bytes([identity]) * 32
    for index, (offset, size) in enumerate(zip(offsets, sizes)):
        put(header, 0x10 + index * 16, 0x100 + offset, offset, size)
        put(header, 0x60 + index * 4, size)
        header[0xa0 + index * 32:0xc0 + index * 32] = hashlib.sha256(image[offset:offset + size]).digest()
    return header + image


def main_module():
    image = bytearray(0x8124)
    image[:0x1000] = struct.pack('<I', NOP) * 0x400
    put(image, 0, 0x14000002, 0x4000, 0xd4000801, 0xd53be034)
    put(image, 0x4000, 0x30444f4d, 0x100, 0x4124, 0xb124, 0x1000, 0x100c + len(FUNCTIONS) * 8)
    for index, (tag, value) in enumerate([(6, 0x4200), (5, 0x4218), (7, 0x4220), (8, 24), (9, 24)]):
        put(image, 0x4100 + index * 16, tag)
        put(image, 0x4108 + index * 16, value)
    put(image, 0x4220, 0x8000)
    put(image, 0x4228, 1027)
    put(image, 0x4230, 0x8100)
    image[0x5000:0x5004] = bytes((1, 0x1b, 3, 0x3b))
    put(image, 0x5004, 0x1fc, len(FUNCTIONS))
    put(image, 0x5200, 16, 0)
    image[0x5208:0x5211] = b'\x01zR\0\x04\x78\x1e\x01\x1b'
    for index, (start, words) in enumerate(sorted(FUNCTIONS.items())):
        put(image, start, *words)
        fde = 0x5240 + 24 * index
        struct.pack_into('<ii', image, 0x500c + 8 * index, start - 0x5000, fde - 0x5000)
        struct.pack_into('<IIiI', image, fde, 16, fde + 4 - 0x5200, start - fde - 8, 4 * len(words))
    image[0x8100], image[-1] = 0xa5, 0x5a
    return nso(image, [0, 0x4000, 0x8000], [0x1000, 0x4000, 0x124], 0x11, 0x7000)


def empty_module():
    image = bytearray(0x6124)
    image[:0x2540] = struct.pack('<I', NOP) * (0x2540 // 4)
    put(image, 0, 0x14000002, 0x3000)
    put(image, 0x100, 0x528a34e0, RET)
    put(image, 0x253c, RET)
    put(image, 0x3000, 0x30444f4d, 0x100, 0x3124, 0xa124, 0x800, 0x814)
    image[0x3800:0x3804] = bytes((1, 0x1b, 3, 0x3b))
    put(image, 0x3804, 0x1fc, 1)
    struct.pack_into('<ii', image, 0x380c, 0x100 - 0x3800, 0x3a40 - 0x3800)
    put(image, 0x3a00, 16, 0)
    image[0x3a08:0x3a11] = b'\x01zR\0\x04\x78\x1e\x01\x1b'
    struct.pack_into('<IIiI', image, 0x3a40, 16, 0x44, 0x100 - 0x3a48, 8)
    put(image, 0x3100, 6)
    put(image, 0x3108, 0x3200)
    put(image, 0x3110, 5)
    put(image, 0x3118, 0x3218)
    image[0x3fff], image[0x5000], image[-1] = 0x6b, 0xa7, 0x5c
    return nso(image, [0, 0x3000, 0x5000], [0x2540, 0x2000, 0x1124], 0x22, 0x7000)


if __name__ == '__main__':
    destination = Path(sys.argv[1]) / 'extract' / 'ExeFS'
    destination.mkdir(parents=True, exist_ok=True)
    for name, contents in [('rtld', empty_module()), ('main', main_module()), ('main.npdm', b'')]:
        (destination / name).write_bytes(contents)
