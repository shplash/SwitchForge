#!/usr/bin/env python3
"""Compile every vendored host source for the iPhone SDK and print what the compiler said.

This is the port's first step, not a test of the port: the host in `Host/` had never been
compiled in this repository, so the only way to find out what it needs is to ask the
compiler one file at a time. Each source is compiled on its own, so a file's failure says
nothing about the files after it, and the whole set reports in one run.

The source list is the one `Host/host/Makefile` builds with — its wildcards, the `_mac`
sources left out (they are the Mac front end, which `front_ios.m` replaces), plus the iOS
sources that implement `front.h` — taken from the tree rather than from `make -n`, because
the Makefile's own generation steps need inputs `make` would run first. The `.S` files are
compiled too, with the same flags: they carry the big-stack entry and the NVN thunks, and
a link without them is not the host.

`Host/ios/Sources` also holds Swift (`Launcher.swift`, `GameMenu.swift`, `LauncherRow.swift`,
`LauncherSettings.swift`, `SaveSyncReport.swift`, `DmHostingController.swift`). `dm_show_launcher`
and `dm_game_menu` are `@_cdecl` definitions in that Swift, so a link of the C and Objective-C
sources alone can never resolve them: the Swift is compiled into a static library first and the
binary is linked with `swiftc`, which is also what brings in the Swift runtime.

The game profile is real, not a stand-in: `Host/games/game.py` is upstream's generator and
`Host/games/0100CD801CE5E000/game.tsv` is Balatro's profile, so `game_profile.h` comes out
exactly as the host's own build makes it. The host's Metal shaders are compiled the same
way, by `Host/gfx/tools/host_msl.py`, which writes `host_msl_gen.h` with one library per
`Host/gfx/msl/*.metal` (the sources alone when the machine has no Metal toolchain).

ccache is used when it is installed, so a second run of an unchanged tree does not compile
again. It cannot hide a stale object: ccache hashes the preprocessed source, every flag and
the compiler itself, so a changed file, header, define or setting misses. `--no-cache` runs
the compiler directly, which is the clean build to compare against.

Usage: Scripts/host-compile-check.py [--game <base title ID>] [--no-cache]
Exit status: 0 when every source compiled, 1 when one did not, 2 when the iPhone SDK is not
on this machine (a Linux runner: nothing here can be compiled there).
"""
import concurrent.futures
import os
import shutil
import subprocess
import sys
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
HOST = os.path.join(ROOT, 'Host')

# The directories whose .c/.m files make up the host, as Host/host/Makefile's wildcards see
# them: `../gfx/*.c`, `../gfx/gl`, `../gfx/nvn`, `../gfx/tex`, `../gfx/vk`, the host itself and
# the iOS sources that implement front.h. `tests/` and `metal/` are not in the host.
TREES = ('gfx', 'gfx/gl', 'gfx/nvn', 'gfx/tex', 'gfx/vk', 'host', 'ios/Sources')

# Upstream's iOS floor: the replay layer uses Metal 4, which is iOS 26.
FLOOR = '26.0'

# The deployment target each file is compiled at. A target above what the toolchain supports
# is rejected before the source is read, and then the job reports a hundred identical version
# errors instead of the files' own; so it is the floor when the SDK allows it, the SDK's own
# version when it does not, and `HOST_DEPLOYMENT` when that is set.
DEPLOYMENT = None


def run(args, **kw):
    return subprocess.run(args, capture_output=True, text=True, **kw)


def sdk_path():
    p = run(['xcrun', '--sdk', 'iphoneos', '--show-sdk-path'])
    return p.stdout.strip() if p.returncode == 0 and p.stdout.strip() else None


def sdk_version():
    p = run(['xcrun', '--sdk', 'iphoneos', '--show-sdk-version'])
    return p.stdout.strip() if p.returncode == 0 and p.stdout.strip() else None


def version_tuple(text):
    out = []
    for part in (text or '').split('.'):
        if not part.isdigit():
            break
        out.append(int(part))
    return tuple(out)


def deployment_target():
    want = os.environ.get('HOST_DEPLOYMENT')
    if want:
        return want
    have = sdk_version() or ''
    return FLOOR if version_tuple(have) >= version_tuple(FLOOR) else (have or FLOOR)


def arguments():
    game, cache = os.environ.get('HOST_GAME', '0100CD801CE5E000'), True
    a = sys.argv[1:]
    while a:
        if a[0] == '--game' and len(a) > 1:
            game, a = a[1], a[2:]
        elif a[0] == '--no-cache':
            cache, a = False, a[1:]
        else:
            sys.exit(f'host-compile-check.py: unknown argument {a[0]}')
    return game, cache and os.environ.get('HOST_COMPILE_CLEAN') != '1'


def profile_header(game_id):
    out = os.path.join(HOST, 'host', 'gen', 'switchforge-app', 'game_profile.h')
    p = run([sys.executable, os.path.join(HOST, 'games', 'game.py'), 'header', game_id, out])
    if p.returncode != 0:
        print(p.stdout, p.stderr, sep='')
        return None
    return out if os.path.isfile(out) else None


def msl_header():
    tool = os.path.join(HOST, 'gfx', 'tools', 'host_msl.py')
    out = os.path.join(HOST, 'host', 'gen', 'msl-iphoneos', 'host_msl_gen.h')
    shaders = sorted(
        os.path.join(HOST, 'gfx', 'msl', n)
        for n in os.listdir(os.path.join(HOST, 'gfx', 'msl'))
        if n.endswith('.metal')
    )
    p = run([sys.executable, tool, '--sdk', 'iphoneos', '--min', DEPLOYMENT, out] + shaders)
    if p.stderr.strip():
        print(p.stderr.strip())
    if p.returncode != 0:
        print(p.stdout, sep='')
        return None
    return out if os.path.isfile(out) else None


def sources():
    out = []
    for tree in TREES:
        d = os.path.join(HOST, *tree.split('/'))
        for name in sorted(os.listdir(d)):
            path = os.path.join(d, name)
            if not os.path.isfile(path) or not name.endswith(('.c', '.m', '.S')):
                continue
            if os.path.splitext(name)[0].endswith('_mac'):
                continue
            out.append(path)
    modules = os.path.join(ROOT, 'App', 'Sources', 'Backend', 'Modules')
    out.append(os.path.join(modules, 'ModuleIndexV3.c'))
    out.append(os.path.join(modules, 'ModuleGateTable.c'))
    return out


def decoder_sources():
    out = []
    vpx = os.path.join(HOST, 'third_party', 'libvpx')
    for root, _, names in os.walk(vpx):
        for name in sorted(names):
            if name.endswith('.c'):
                out.append(os.path.join(root, name))
    dav = os.path.join(HOST, 'third_party', 'dav1d')
    for name in sorted(os.listdir(os.path.join(dav, 'src'))):
        if name.endswith('.c') and not name.endswith('_tmpl.c'):
            out.append(os.path.join(dav, 'src', name))
    out.append(os.path.join(dav, 'src', 'arm', 'cpu.c'))
    for name in sorted(os.listdir(os.path.join(dav, 'config', 'tmpl'))):
        if name.endswith('.c'):
            out.append(os.path.join(dav, 'config', 'tmpl', name))
    for name in sorted(os.listdir(os.path.join(dav, 'src', 'arm', '64'))):
        if name.endswith('.S') and not name.endswith('_tmpl.S') and name != 'util.S':
            out.append(os.path.join(dav, 'src', 'arm', '64', name))
    return out


def includes(game_id, msl):
    dirs = [
        os.path.join(HOST, 'host'),
        os.path.join(HOST, 'host', 'gen', 'switchforge-app'),
        os.path.dirname(msl),
        os.path.join(HOST, 'gfx'),
        os.path.join(HOST, 'gfx', 'gl'),
        os.path.join(HOST, 'gfx', 'nvn'),
        os.path.join(HOST, 'gfx', 'nvn', 'include'),
        os.path.join(HOST, 'gfx', 'tex'),
        os.path.join(HOST, 'gfx', 'vk'),
        os.path.join(HOST, 'ios', 'Sources'),
        os.path.join(HOST, 'third_party', 'dav1d'),
        os.path.join(HOST, 'third_party', 'dav1d', 'config'),
        os.path.join(HOST, 'third_party', 'dav1d', 'include'),
        os.path.join(HOST, 'third_party', 'libvpx'),
        os.path.join(HOST, 'third_party', 'libvpx', 'config'),
        os.path.join(HOST, 'third_party', 'stb_vorbis'),
        os.path.join(HOST, 'third_party', 'vulkan-headers', 'include'),
    ]
    return [f'-I{d}' for d in dirs if os.path.isdir(d)]


class Toolchain:
    def __init__(self, clang, sysroot, incs, ccache, objdir):
        self.clang, self.sysroot, self.incs = clang, sysroot, incs
        self.ccache, self.objdir = ccache, objdir

    def command(self, src):
        c = [self.clang, '-isysroot', self.sysroot]
        c += ['-arch', 'arm64', f'-miphoneos-version-min={DEPLOYMENT}', '-mcpu=apple-m1']
        c += ['-O0', '-w']
        if src.endswith('.c'):
            c += ['-std=gnu11']
        elif src.endswith('.m'):
            c += ['-fobjc-arc']
        if os.path.basename(src) == 'main.c':
            c += ['-Dmain=dm_main']
        c += self.incs
        obj = os.path.join(self.objdir, os.path.relpath(src, HOST).replace(os.sep, '__') + '.o')
        c += ['-c', src, '-o', obj]
        if self.ccache:
            c = [self.ccache] + c
        return c, obj


def compile_one(tool, src):
    cmd, obj = tool.command(src)
    os.makedirs(os.path.dirname(obj), exist_ok=True)
    p = run(cmd)
    return src, p.returncode, p.stderr


def metal_one(src):
    c = [
        'xcrun', '-sdk', 'iphoneos', 'metal',
        f'-mios-version-min={DEPLOYMENT}',
        '-c', src, '-o', os.devnull,
    ]
    p = run(c)
    return src, p.returncode, p.stderr


def errors(text, limit=12):
    seen, out = set(), []
    for line in text.splitlines():
        if not any(k in line for k in ('error:', 'Undefined symbols', 'referenced from:',
                                       'ld: ', 'duplicate symbol', 'symbol(s) not found')):
            continue
        line = line.replace(ROOT + os.sep, '').strip()
        if line in seen:
            continue
        seen.add(line)
        out.append('    ' + line)
        if len(out) == limit:
            out.append('    (the rest of this file\'s diagnostics are in the job log above)')
            break
    return out


FRAMEWORKS = (
    'Metal', 'MetalFX', 'QuartzCore', 'UIKit', 'WebKit', 'UserNotifications',
    'GameController', 'CoreBluetooth', 'CoreHaptics', 'CoreMotion', 'AudioToolbox',
    'VideoToolbox', 'CoreMedia', 'CoreVideo', 'ImageIO', 'UniformTypeIdentifiers',
    'CoreGraphics', 'Foundation', 'AVFAudio', 'CloudKit', 'CoreLocation', 'CoreText',
)

SWIFT_BRIDGING_HEADER = ('ios', 'Sources', 'DmIOS-Bridging-Header.h')


def swift_sources():
    d = os.path.join(HOST, 'ios', 'Sources')
    return [os.path.join(d, n) for n in sorted(os.listdir(d)) if n.endswith('.swift')]


def swift_library(incs, objdir):
    srcs = swift_sources()
    out = os.path.join(objdir, 'libDmHostSwift.a')
    os.makedirs(objdir, exist_ok=True)
    c = ['xcrun', '-sdk', 'iphoneos', 'swiftc',
         '-target', f'arm64-apple-ios{DEPLOYMENT}', '-module-name', 'DmHost', '-Onone',
         '-import-objc-header', os.path.join(HOST, *SWIFT_BRIDGING_HEADER)]
    for i in incs:
        c += ['-Xcc', i]
    c += ['-emit-library', '-static', '-o', out] + srcs
    p = run(c)
    if p.returncode != 0 or not os.path.isfile(out):
        return None, p.stderr or p.stdout
    print(f'swift: {len(srcs)} sources → {os.path.relpath(out, ROOT)}')
    return out, None


def archive_and_link(objdir, swiftlib):
    objects = sorted(os.path.join(objdir, n) for n in os.listdir(objdir) if n.endswith('.o'))
    archive = os.path.join(HOST, 'host', 'gen', 'libdmhost.a')
    listing = os.path.join(objdir, 'objects.txt')
    with open(listing, 'w') as f:
        f.write('\n'.join(objects) + '\n')
    p = run(['libtool', '-static', '-o', archive, '-filelist', listing])
    if p.returncode != 0:
        return archive, 'libtool could not build the archive\n' + p.stderr
    print(f'archive: {os.path.relpath(archive, ROOT)} ({len(objects)} objects)')

    image = os.path.join(HOST, 'host', 'gen', 'dmhost-test')
    c = ['xcrun', '-sdk', 'iphoneos', 'swiftc',
         '-target', f'arm64-apple-ios{DEPLOYMENT}',
         '-o', image, '-Xlinker', '-headerpad', '-Xlinker', '0x8000', '-Xlinker', '-ObjC',
         swiftlib, archive]
    for name in FRAMEWORKS:
        c += ['-framework', name]
    p = run(c)
    if p.returncode != 0:
        return archive, 'the archive links nowhere yet:\n' + p.stderr
    print(f'linked: {os.path.relpath(image, ROOT)}')
    return archive, None


def main():
    global DEPLOYMENT
    started = time.monotonic()

    sysroot = sdk_path()
    if not sysroot:
        print('host compile check: xcrun cannot find the iphoneos SDK on this machine, so')
        print('nothing here can be compiled. The source checks still run on its own job.')
        return 2
    DEPLOYMENT = deployment_target()
    game_id, want_cache = arguments()

    xcode = run(['xcodebuild', '-version']).stdout.strip().replace('\n', ', ')
    print(f'xcodebuild: {xcode or "not found"}')
    print(f'iphoneos SDK: {sdk_version() or "unknown"} at {sysroot}')
    print(f'deployment target: iOS {DEPLOYMENT} (HOST_DEPLOYMENT overrides it)')
    print('architecture: arm64, -mcpu=apple-m1, ARC on .m, gnu11 on .c, -O0 -w')

    ccache = shutil.which('ccache') if want_cache else None
    print('compiler cache: ' + (ccache or 'not used (--no-cache or HOST_COMPILE_CLEAN=1)'))

    profile = profile_header(game_id)
    if not profile:
        print(f'host compile check: could not generate the game profile of {game_id}')
        return 1
    print(f'game profile: Host/games/{game_id}/game.tsv → {os.path.relpath(profile, ROOT)}')

    msl = msl_header()
    if not msl:
        print('host compile check: the host\'s shader libraries could not be generated')
        return 1
    print(f'shader libraries: {os.path.relpath(msl, ROOT)}')

    incs = includes(game_id, msl)
    srcs = sources() + decoder_sources()
    objdir = os.path.join(HOST, 'host', 'gen', 'obj')
    print(f'sources: {len(srcs)} files from {", ".join(TREES)}')
    print('header paths: ' + ' '.join(f'-I{os.path.relpath(i[2:], ROOT)}' for i in incs))
    print(f'objects: {os.path.relpath(objdir, ROOT)}')
    print()
    sys.stdout.flush()

    tool = Toolchain(run(['xcrun', '-sdk', 'iphoneos', '-f', 'clang']).stdout.strip() or 'clang',
                     sysroot, incs, ccache, objdir)
    compiled_at = time.monotonic()
    failures = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=os.cpu_count() or 4) as ex:
        for src, rc, err in ex.map(lambda s: compile_one(tool, s), srcs):
            rel = os.path.relpath(src, ROOT)
            if rc == 0:
                print(f'PASS {rel}')
                continue
            failures.append((rel, err))
            print(f'FAIL {rel}')
    sources_seconds = time.monotonic() - compiled_at
    print(f'{len(srcs)} sources in {sources_seconds:.1f} s')
    sys.stdout.flush()

    if not failures:
        swiftlib, err = swift_library(incs, objdir)
        if err:
            failures.append(('the host\'s Swift sources', err))
        else:
            archive, err = archive_and_link(objdir, swiftlib)
            if err:
                failures.append(('the link', err))
        sys.stdout.flush()

    # host_msl.py compiled every shader into a library above, or failed naming the file that
    # did not compile, so the per-file loop below runs only when it got no further than that.
    print()
    print('===== the host\'s Metal shaders =====')
    metal_failed = []
    metal_at = time.monotonic()
    if os.path.basename(os.path.dirname(msl)) == 'msl-iphoneos':
        print(f'compiled into the libraries above ({msl})')
    else:
        shaders = sorted(
            os.path.join(HOST, 'gfx', 'msl', n)
            for n in os.listdir(os.path.join(HOST, 'gfx', 'msl'))
            if n.endswith('.metal')
        )
        with concurrent.futures.ThreadPoolExecutor(max_workers=os.cpu_count() or 4) as ex:
            for src, rc, err in ex.map(metal_one, shaders):
                rel = os.path.relpath(src, ROOT)
                if rc != 0:
                    metal_failed.append((rel, err))
                    print(f'FAIL {rel}')
    print(f'{time.monotonic() - metal_at:.1f} s')

    print()
    print('===== what the compiler said, in one line =====')
    print(f'sources: {len(srcs)} compiled, {len(failures)} failed')
    print('metal:   ' + ('all compiled' if not metal_failed else f'{len(metal_failed)} failed'))
    if failures or metal_failed:
        print()
        print('the errors, last, so they survive the end of a truncated log:')
        for rel, err in failures + metal_failed:
            print(f'  {rel}')
            for line in errors(err):
                print(line)

    if ccache:
        stats = run([ccache, '-s'])
        print()
        print('===== ccache (filled by the previous run) =====')
        print(stats.stdout.strip() or stats.stderr.strip())

    print()
    print(f'total: {time.monotonic() - started:.1f} s')
    if failures or metal_failed:
        print()
        print('A failure here is the port\'s next task, not a regression: this job records')
        print('where the host stands, and its log is what the next change is made from.')
        return 1
    print()
    print(f'every vendored source compiled for iphoneos into {os.path.relpath(objdir, ROOT)}.')
    return 0


if __name__ == '__main__':
    sys.exit(main())
