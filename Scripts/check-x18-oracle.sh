#!/usr/bin/env bash
set -euo pipefail

: "${SF_X18_CLI:?SF_X18_CLI must name the built native sf-x18-producer executable}"
root="$(cd "$(dirname "$0")/.." && pwd)"
temporary="$(mktemp -d "${TMPDIR:-/tmp}/sf-x18-oracle.XXXXXX")"
trap 'rm -rf "$temporary"' EXIT
vendor="$temporary/Vendor/NxNative"

python3 -B - "$root" "$vendor" <<'PY'
import hashlib
import importlib.util
from pathlib import Path, PurePosixPath
import sys
import tarfile
import urllib.request

root, vendor = map(Path, sys.argv[1:])
spec = importlib.util.spec_from_file_location('x18_oracle_patch', root / 'Scripts/patch-nxnative-x18.py')
helper = importlib.util.module_from_spec(spec)
spec.loader.exec_module(helper)
revision = 'a2b819fd787a7370776edce5936e6a9577961150'
if helper.PINNED_REVISION != revision or (root / 'Vendor/NXNNATIVE_REVISION').read_text().strip() != revision:
    raise SystemExit('oracle bootstrap revision disagrees with the tracked NxNative pin')

class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, request, response, code, message, headers, target):
        raise RuntimeError(f'oracle bootstrap refuses a redirect away from the pinned codeload URL: {target}')

url = f'https://codeload.github.com/seedds/nxnative/tar.gz/{revision}'
opener = urllib.request.build_opener(NoRedirect)
count = 0
with opener.open(url, timeout=60) as response, tarfile.open(fileobj=response, mode='r|gz') as archive:
    for member in archive:
        parts = PurePosixPath(member.name).parts
        if not parts or parts[0] != f'nxnative-{revision}' or '..' in parts:
            raise RuntimeError(f'unexpected pinned archive path: {member.name}')
        relative = PurePosixPath(*parts[1:])
        selected = relative.as_posix() == 'LICENSE' or (
            len(relative.parts) == 3 and relative.parts[:2] == ('dm', 'tools') and relative.suffix == '.py')
        if not selected:
            continue
        if not member.isfile() or member.size > 8 * 1024 * 1024:
            raise RuntimeError(f'invalid oracle source member: {member.name}')
        destination = vendor.joinpath(*relative.parts)
        if destination.exists():
            raise RuntimeError(f'duplicate oracle source member: {member.name}')
        destination.parent.mkdir(parents=True, exist_ok=True)
        destination.write_bytes(archive.extractfile(member).read())
        count += 1

source = vendor / 'dm/tools/patch_nso.py'
if hashlib.sha256(source.read_bytes()).hexdigest() != helper.ORIGINAL_SHA256:
    raise SystemExit('pristine pinned patch_nso.py does not match the tracked ORIGINAL_SHA256')
if (vendor / 'LICENSE').read_text() != helper.UPSTREAM_LICENSE:
    raise SystemExit('pinned oracle MIT license does not match the tracked attribution')
helper.apply_patch(source, revision)
if hashlib.sha256(source.read_bytes()).hexdigest() != helper.PATCHED_SHA256:
    raise SystemExit('patched oracle does not match the tracked PATCHED_SHA256')
(vendor / 'REVISION').write_text(revision + '\n')
print(f'x18 oracle: {revision}, {count} tool/license files, {vendor}', flush=True)
PY

export SF_X18_ORACLE="$vendor"
python3 -B "$root/Scripts/tests/test_x18_native.py" "$@"
