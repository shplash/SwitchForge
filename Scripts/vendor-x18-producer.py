#!/usr/bin/env python3
import argparse
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import shutil
import tarfile
import tempfile
import urllib.request

REVISION = '5b8d815c0b4accc63c4591e141caa2b667b31421'
ARCHIVE_SHA256 = 'd1edac96165ea4fd90e9c960cde951378665e2050876bef0ef21a349f4871e53'
URL = f'https://codeload.github.com/Absenti/iBuilder/legacy.tar.gz/{REVISION}'
ROOT = Path(__file__).resolve().parents[1]
CRATES = ('ibuilder-rewrite', 'ibuilder-nso', 'ibuilder-a64', 'ibuilder-testkit')


def digest(path):
    h = hashlib.sha256()
    with path.open('rb') as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b''):
            h.update(chunk)
    return h.hexdigest()


def selected(path):
    if path in ('Cargo.toml', 'Cargo.lock', 'LICENSE', 'NOTICE.md'):
        return True
    parts = PurePosixPath(path).parts
    return (len(parts) >= 3 and parts[0] == 'crates' and parts[1] in CRATES
            and (parts[2] == 'Cargo.toml' or parts[2] == 'src'))


def verify(destination):
    manifest_path = destination / 'MATERIALIZED.json'
    if not manifest_path.is_file():
        raise ValueError(f'{destination} has no materialization manifest')
    manifest = json.loads(manifest_path.read_text())
    pinned = json.loads((ROOT / 'Producer/upstream-files.json').read_text())
    if manifest != pinned or manifest.get('revision') != REVISION or manifest.get('archive_sha256') != ARCHIVE_SHA256:
        raise ValueError('The existing materialization has a different pinned source manifest')
    if any(p.is_symlink() for p in destination.rglob('*')):
        raise ValueError('The materialized producer contains a symbolic link')
    expected = pinned['files']
    actual = {str(p.relative_to(destination)): digest(p) for p in destination.rglob('*')
              if p.is_file() and p.name != 'MATERIALIZED.json'}
    if actual != expected:
        raise ValueError('The materialized producer files were modified or are incomplete')
    return manifest


def materialize(archive, destination):
    if digest(archive) != ARCHIVE_SHA256:
        raise ValueError('The iBuilder archive SHA-256 does not match the pinned revision')
    destination.parent.mkdir(parents=True, exist_ok=True)
    if destination.exists():
        verify(destination)
        return False
    with tempfile.TemporaryDirectory(prefix='.ibuilder-', dir=destination.parent) as temporary:
        staging = Path(temporary) / 'source'
        staging.mkdir()
        hashes = {}
        with tarfile.open(archive, 'r:gz') as source:
            for member in source:
                parts = PurePosixPath(member.name).parts
                if len(parts) < 2 or member.isdir():
                    continue
                relative = '/'.join(parts[1:])
                if not selected(relative):
                    continue
                if '..' in parts or not member.isfile() or relative in hashes:
                    raise ValueError(f'Unsafe or duplicate archive member: {relative}')
                target = staging / relative
                target.parent.mkdir(parents=True, exist_ok=True)
                handle = source.extractfile(member)
                if handle is None:
                    raise ValueError(f'Cannot read archive member: {relative}')
                with handle, target.open('wb') as output:
                    shutil.copyfileobj(handle, output)
                target.chmod(member.mode & 0o777)
                hashes[relative] = digest(target)
        required = {'Cargo.toml', 'Cargo.lock', 'LICENSE', 'NOTICE.md'}
        required.update(f'crates/{name}/{file}' for name in CRATES for file in ('Cargo.toml', 'src/lib.rs'))
        if not required.issubset(hashes):
            raise ValueError('The pinned source archive is missing required producer files')
        manifest = {'revision': REVISION, 'archive_sha256': ARCHIVE_SHA256,
                    'source': URL, 'files': dict(sorted(hashes.items()))}
        pinned = json.loads((ROOT / 'Producer/upstream-files.json').read_text())
        if manifest != pinned:
            raise ValueError('The extracted producer files differ from the pinned source manifest')
        (staging / 'MATERIALIZED.json').write_text(json.dumps(manifest, indent=2) + '\n')
        staging.rename(destination)
    verify(destination)
    return True


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--archive', type=Path)
    parser.add_argument('--destination', type=Path, default=ROOT / 'Producer/.vendor/ibuilder')
    parser.add_argument('--verify', action='store_true')
    args = parser.parse_args()
    if args.verify:
        manifest = verify(args.destination)
        print(f'iBuilder {REVISION}: verified {len(manifest["files"])} source files')
        return
    if args.archive:
        archive = args.archive
    else:
        cache = args.destination.parent / f'ibuilder-{REVISION}.tar.gz'
        cache.parent.mkdir(parents=True, exist_ok=True)
        if not cache.exists():
            descriptor, name = tempfile.mkstemp(prefix='.download-', dir=cache.parent)
            try:
                with os.fdopen(descriptor, 'wb') as output, urllib.request.urlopen(URL, timeout=120) as response:
                    total = 0
                    while chunk := response.read(1024 * 1024):
                        total += len(chunk)
                        if total > 64 * 1024 * 1024:
                            raise ValueError('The producer source archive exceeds 64 MiB')
                        output.write(chunk)
                if digest(Path(name)) != ARCHIVE_SHA256:
                    raise ValueError('The downloaded producer archive failed SHA-256 verification')
                Path(name).rename(cache)
            finally:
                Path(name).unlink(missing_ok=True)
        archive = cache
    changed = materialize(archive, args.destination)
    print(f'iBuilder {REVISION}: {"materialized" if changed else "verified"} at {args.destination}')


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError, tarfile.TarError) as error:
        raise SystemExit(f'vendor-x18-producer: {error}') from None
