import argparse
import hashlib
import os
from pathlib import Path
import stat
import tempfile


PINNED_REVISION = 'a2b819fd787a7370776edce5936e6a9577961150'
UPSTREAM_SOURCE = f'https://github.com/seedds/nxnative/blob/{PINNED_REVISION}/dm/tools/patch_nso.py'
UPSTREAM_LICENSE = '''MIT License

Copyright (c) 2026 seedds

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
'''
ORIGINAL_SHA256 = '6e01df8401e825b4d0df714935da1539f848391752b08ee50a04badb3c684f72'
PATCHED_SHA256 = '963bc74510ddc49bece95dfe5c66dc64723ab6ce0cd4f1d9f4078f78b56e3ae4'
LEGACY_SHA256 = '6970dadde3c89144ae461ac19fe769b98f1219ad48db707fd790f1b2d9ebe3b2'
MIGRATED_SHA256 = '1140600700234db606826d0ebbff14b137c5868cb7e3a39dde39b3dd1055969b'
ORIGINAL_SCAN = b'''    out, a = set(), lo
    while a < hi:
        end = min(hi, a + 0x4000); last = a - 4
        for addr, size, mn, op in md_lite.disasm_lite(bytes(IMG[a:end]), a):
            last = addr
            if R18.search(op): out.add(addr)
'''
LEGACY_SCAN = b'''    out, a = set(), lo
    image = memoryview(IMG)
    while a < hi:
        end = min(hi, a + 0x4000); last = a - 4
        while True:
            try:
                for addr, size, mn, op in md_lite.disasm_lite(image[a:end], a):
                    last = addr
                    if R18.search(op): out.add(addr)
                break
            except capstone.CsError as e:
                if e.errno != capstone.CS_ERR_MEM or end - a <= 4:
                    raise RuntimeError(f'Capstone could not allocate while decoding x18 scan chunk [{a:#x}, {end:#x})') from e
                end = a + max(4, ((end - a) // 2) & ~3)
'''
PATCHED_SCAN = b'''    out, a = set(), lo
    image = memoryview(IMG)
    while a < hi:
        end = min(hi, a + 0x4000)
        while True:
            last = a - 4
            try:
                for addr, size, mn, op in md_lite.disasm_lite(image[a:end], a):
                    last = addr
                    if R18.search(op): out.add(addr)
                break
            except capstone.CsError as e:
                if e.errno != capstone.CS_ERR_MEM:
                    raise
                if end - a <= 4:
                    raise RuntimeError(f'Capstone could not allocate while decoding x18 scan chunk [{a:#x}, {end:#x})') from e
                end = a + max(4, ((end - a) // 2) & ~3)
'''


def patched_source(source, revision=PINNED_REVISION):
    if revision != PINNED_REVISION:
        raise ValueError(f'unsupported nxnative revision {revision}; expected {PINNED_REVISION}')
    digest = hashlib.sha256(source).hexdigest()
    if digest in (PATCHED_SHA256, MIGRATED_SHA256):
        return source
    if digest == ORIGINAL_SHA256:
        old, expected = ORIGINAL_SCAN, PATCHED_SHA256
    elif digest == LEGACY_SHA256:
        old, expected = LEGACY_SCAN, MIGRATED_SHA256
    else:
        raise ValueError(f'unsupported patch_nso.py SHA-256 {digest}; expected {ORIGINAL_SHA256}')
    if source.count(old) != 1:
        raise ValueError('expected exactly one original x18 scanner')
    updated = source.replace(old, PATCHED_SCAN, 1)
    if hashlib.sha256(updated).hexdigest() != expected:
        raise ValueError('patched x18 scanner SHA-256 does not match')
    return updated


def apply_patch(path, revision=PINNED_REVISION):
    path = Path(path)
    source = path.read_bytes()
    updated = patched_source(source, revision)
    if updated == source:
        return False
    temporary = None
    try:
        with tempfile.NamedTemporaryFile(dir=path.parent, prefix=f'.{path.name}.', delete=False) as output:
            temporary = Path(output.name)
            output.write(updated)
        os.chmod(temporary, stat.S_IMODE(path.stat().st_mode))
        if path.read_bytes() != source:
            raise ValueError(f'{path} changed while preparing the scanner patch')
        os.replace(temporary, path)
    finally:
        if temporary is not None:
            temporary.unlink(missing_ok=True)
    return True


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('source', nargs='?', type=Path,
                        default=Path(__file__).resolve().parents[1] / 'Vendor/NxNative/dm/tools/patch_nso.py')
    parser.add_argument('--revision', default=PINNED_REVISION)
    args = parser.parse_args()
    try:
        changed = apply_patch(args.source, args.revision)
    except (OSError, ValueError) as error:
        parser.exit(1, f'patch-nxnative-x18: {error}\n')
    print(f'patch-nxnative-x18: {"applied" if changed else "already applied"}, {args.source}')


if __name__ == '__main__':
    main()
