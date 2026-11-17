# The host: vendored, compiled, linked, and carried by the app

The host in `Host/` is nxnative's own code, vendored from `_research-nxnative` (MIT). It now
compiles for `iphoneos`, links as one arm64 binary, and is compiled into the `SwitchForge` app
target, so the app the sideloader installs carries the runtime that answers a Switch game's
system calls. What that does **not** mean is that a game runs: the pipeline's rewritten
modules are not loaded by the loader yet, no shader has been translated to Metal, and no game
has been started on a phone.

## What is in the repository now

| Path | What it is | Size |
|---|---|---|
| `Host/host/` | the HLE host: `loader.c`, `hle_*.c`, `front_mac.m`/`web_apple.m`, `romfs_image.h`, `romfs_identity.h`, `entry.S`, and 70-odd shared-memory/audio/pad sources | ~84 files |
| `Host/gfx/nvn/` | NVN on Metal: `nvn_mtl.m` (17,233 lines), `nvn_thunks.S` (16,360), `hle_nvn.c`, `nvn_tex.c`, `nvn_refl.m`, `nvn_owner.m`, `include/nvn.h` | 47 files |
| `Host/gfx/msl/` | the Metal shaders the replay layer compiles and uses | 14 `.metal` files |
| `Host/gfx/tex/` | texture decode and format conversion | 8 files |
| `Host/gfx/gl/` | `hle_gl.m`: OpenGL 4.5 on Metal, which is how Balatro (LÖVE through SDL) draws | 2,137 lines |
| `Host/gfx/vk/` | `hle_vk.m`: the Vulkan layer, for games that bind `vkCreateInstance` | 1,773 lines |
| `Host/gfx/*.c` | `hle_vi.c` (the display layer) and `hle_nv.c` | 209 lines |
| `Host/ios/Sources/` | upstream's app shell: `main.m`, `front_ios.m`, `DmGamepad.m`, `CloudSaves.m`, `SaveSync.m`, and the launcher, menu and row Swift | 18 files |
| `Host/ios/tools/` | upstream's build generators, kept for reference: `gen_build.py`, `gen_embed.py`, `stage_resources.sh`, `pack_ipa.py` | 10 files |
| `Host/games/` | `game.py` and Balatro's `game.tsv`, which generate `game_profile.h` | 2 files |
| `Host/third_party/` | libvpx, dav1d, `stb_vorbis.c` and the Vulkan headers — what `hle_movie*.c` and `hle_codec_video.c` include | ~230 files |
| `Host/gfx/tools/host_msl.py` | compiles `Host/gfx/msl/*.metal` into `host_msl_gen.h`, one library per shader | 57 lines |

It is about 60,000 lines including the generated-looking tables. Every `.c`, `.m` and `.S`
file of it is a member of the app target (`project.yml`), except the Mac front end
(`front_mac.m`), the host's own test programs (`Host/host/tests`), and the pieces that are
included by other files rather than compiled alone (`dav1d`'s `*_tmpl.*` and `arm/asm.S`).

## What upstream's build does, and what this port does instead

From `dm/ios/project.yml`, `dm/host/Makefile` and the generators in `dm/ios/tools`:

- **The source set is generated, not listed.** `gen_build.py` reads the compile commands of
  `dm/host/Makefile` and writes `Gen/src/*.c` plus `Gen/dm.xcconfig` with the header paths and
  the frameworks. This port lists the same trees in `project.yml` instead, and keeps
  `Scripts/host-compile-check.py` as the job that compiles every source on its own.
- **The game is embedded as assembly.** `gen_embed.py` turns the rewritten modules into
  `Gen/embed.S`. This port does not: the game's code is written into `__TEXT,__dmcode`, a
  32 MiB section reserved at link time by `ExecutableReservation.c`, on the phone.
- **Per-game resources are copied in.** `Gen/dm` holds the fixups tables, the shader map and
  the `c1`/warm-up lists; `stage_resources.sh` copies them and the game's files into the
  bundle. The equivalent paths on this side are named in `HostBundle` (`RomFSIdentity.swift`),
  and the game-data image is now published at `Documents/romfs.img` by the package stage.
- **The shaders are compiled at build time.** `Host/gfx/tools/host_msl.py` compiles
  `Host/gfx/msl/*.metal` into `host_msl_gen.h`, one library per shader, and it runs as a
  pre-build script of the app target, so the host compiles no MSL at run time.
- **The target's settings are not the defaults**, and the app target now takes them on:
  iOS **26.0** (the replay layer uses Metal 4), `OTHER_CFLAGS = -mcpu=apple-m1` (the host
  assembly uses LSE atomics the default baseline rejects), `CLANG_ENABLE_OBJC_ARC = YES`,
  `GCC_C_LANGUAGE_STANDARD = gnu11`, `GCC_WARN_INHIBIT_ALL_WARNINGS = YES`.

## The two `main` functions, and how the app has one entry point

`Host/host/main.c` defines the host's `main`, and `Host/ios/Sources/main.m` defines a
`UIApplicationMain`. The app already has one (`@main struct SwitchForgeApp`), so:

- `Host/host/main.c` is compiled with `-Dmain=dm_main`, which is exactly what upstream's
  Makefile does for the Mac build; `dm_ios_main()` calls it.
- `Host/ios/Sources/main.m` is compiled with `-Dmain=dm_ios_app_main`, so its `main` cannot
  become a second entry point, and its boot half is exposed as `dm_ios_main()`.
- `App/Sources/Host/HostRuntime.swift` calls `dm_ios_main()` when the player taps Play, then
  presents `front_ios_root()` (upstream's own root view: the picture, the touch gamepad, the
  settings screen and the in-game menu) through a `UIViewControllerRepresentable`.
- `App/Sources/Host/SwitchForgeHost-Bridging-Header.h` imports upstream's
  `DmIOS-Bridging-Header.h` and declares the entry points the Swift needs.

`dm_ios_main` is the boot half only: game files, environment, log and module preload. It runs
on Play rather than at launch because it looks for the game's files, and a build can finish
after the app was opened.

## The order the port happens in, and where it stands

1. **Compile the host for `iphoneos`** — done. `Scripts/host-compile-check.py` runs as the
   `host` job: 263 sources, every one compiled, then archived and linked with `swiftc`.
   The job selects the newest Xcode installed (26.3, iOS 26.2 SDK) because the image's default
   has no Metal 4; ccache holds the objects between runs.
2. **Compile the Metal sources** — done, by `host_msl.py` as a pre-build script; the host reads
   one library per shader out of `host_msl_gen.h`.
3. **Link the host into the app target** — done. The app is iOS 26.0, the tests are not (they
   are Foundation only, and the scheme does not build the app for `test`).
4. **Replace `Gen/embed.S` with `getsectiondata`** — not done. `loader.c` reads the game's
   rewritten modules from symbols the generator used to write; it has to find them in
   `__TEXT,__dmcode` instead. Until this is done the loader in the app has no modules.
5. **Ship the game's resources** where `HostBundle` says — partly. The image is published at
   `Documents/romfs.img` (`RomFSIdentity.publish`, called by the package stage). `dm/`
   tables, `msl/` libraries and the optional `pso/` archive are not staged yet.
6. **Run Balatro on the phone** and read the host's own log (`Documents/log.txt`). Not done;
   until then every claim about running a game is a claim about code that has never executed.

## What must not be claimed until it is true

- That a game runs. None has run through this host, on this project's app, ever.
- That the pipeline's modules are loaded. They are written and put into the executable; the
  loader in the app does not read them out of `__TEXT,__dmcode` yet.
- That stage 7's shaders are translated. They are not: `dmsh_xlate` is a committed .NET
  binary upstream, and `ShaderSplitter` only extracts.
- That Balatro's OpenGL path works. `hle_gl.m` compiles, but its shader library comes from a
  `DM_GL_CAPTURE` run of the game on a Mac translated by `gl_shaders.py` with glslang, and
  nothing in this repository produces either half on a phone.
