# The host, vendored and not yet built

Build 151 finished ten stages and wrote an IPA that carries Balatro's rewritten code and
does not run it. The reason is in one sentence: there is no host. This file records what
was vendored, what upstream's own build does with it, and the order the port has to
happen in. Nothing here is claimed to work; nothing in `Host/` is compiled by this
project's Xcode target yet.

## What is in the repository now

Copied from `_research-nxnative` (MIT, `dm/` at the commit this workspace holds):

| Path | What it is | Size |
|---|---|---|
| `Host/host/` | the HLE host: `loader.c`, `hle_*.c`, `front_mac.m`/`web_apple.m`, `romfs_image.h`, `romfs_identity.h`, `entry.S`, and 70-odd shared-memory/audio/pad sources | ~84 files |
| `Host/gfx/nvn/` | NVN on Metal: `nvn_mtl.m` (17,231 lines), `nvn_thunks.S` (16,360), `hle_nvn.c`, `nvn_tex.c`, `nvn_refl.m`, `nvn_owner.m`, `include/nvn.h` | 46 files |
| `Host/gfx/msl/` | the Metal shaders the replay layer compiles and uses | 14 `.metal` files |
| `Host/gfx/tex/` | texture decode and format conversion | 8 files |
| `Host/ios/Sources/` | upstream's app shell: `main.m`, `front_ios.m`, `DmGamepad.m`, `CloudSaves.m`, `SaveSync.m`, the launcher Swift | 18 files |
| `Host/ios/tools/` | upstream's build generators: `gen_build.py`, `gen_embed.py`, `gen_resources.py`, `ios_metal.py`, `stage_resources.sh`, `pack_ipa.py` | 10 files |
| `Host/gfx/gl/` | `hle_gl.m`: OpenGL 4.5 on Metal, which is how Balatro (LÖVE through SDL) and Digimon draw | 2,137 lines |
| `Host/gfx/vk/` | `hle_vk.m`: the Vulkan layer, for games that bind `vkCreateInstance` | 1,773 lines |
| `Host/gfx/*.c` | `hle_vi.c` (the display layer) and `hle_nv.c`, which the Makefile's `../gfx/*.c` wildcard takes | 209 lines |
| `Host/third_party/` | libvpx, dav1d, `stb_vorbis.c` and the Vulkan headers — what `hle_movie*.c` and `hle_codec_video.c` include | ~230 files |
| `Host/gfx/tools/host_msl.py` | compiles `Host/gfx/msl/*.metal` into `host_msl_gen.h`, one library per shader | 57 lines |

It is ~60,000 lines including generated-looking tables (`nvn_thumps.S`, `nvn_mtl.m`).
None of it is referenced by `project.yml`, so the app target is exactly as it was.

## What upstream's build actually does

From `dm/ios/project.yml`, `dm/host/Makefile` and the generators in `dm/ios/tools`:

- **The source set is generated, not listed.** `gen_build.py` reads the compile commands of
  `dm/host/Makefile` and writes `Gen/src/*.c` — copies of the files that Makefile says make
  up a host — plus `Gen/dm.xcconfig`, which carries the header search paths and the
  frameworks. `dm/ios/project.yml` compiles `Gen/src`, not `dm/host`.
- **The game is embedded as assembly.** `gen_embed.py` turns the rewritten modules and the
  `*.fixups.tsv` tables into `Gen/embed.S`, which `dm/ios/project.yml` compiles as
  `Gen/embed.S`. That is upstream's answer to "the app cannot link at run time".
- **Per-game resources are copied in.** `Gen/dm` holds the fixups tables, the shader map,
  the `c1` list and the warm-up list; `stage_resources.sh` copies them and the game's own
  files into the bundle.
- **The shaders are compiled at build time.** `ios_metal.py` runs Xcode's Metal compiler over
  `dm/gfx/msl/*.metal`; the replay layer loads the resulting `.metallib`.
- **The target's settings are not the defaults.** iOS **26.0** minimum (the replay layer uses
  Metal 4), `OTHER_CFLAGS = -mcpu=apple-m1` (the host assembly uses LSE atomics the default
  baseline rejects), `CLANG_ENABLE_OBJC_ARC = YES`, `GCC_C_LANGUAGE_STANDARD = gnu11`,
  `GCC_WARN_INHIBIT_ALL_WARNINGS = YES`.

SwitchForge's app is iOS **16.0**, has no asset catalog, no bridging header beyond what
`ExecutableReservation.c` needs, and no Metal shader compilation step. Four of those five
settings are things the port has to take on, and the iOS 26 floor alone changes what the
app can be installed on.

## What SwitchForge has that upstream does not

Upstream generates an executable per game. SwitchForge writes into `__TEXT,__dmcode`, a
32 MiB section reserved at link time (`ExecutableReservation.c`), so the host binary is
built **once** by CI and the game's code is placed into it on the phone. That is why the
port is not a copy of upstream's build:

- `Gen/embed.S` is not needed. The host has to find the game's sections through
  `getsectiondata("__TEXT", "__dm<name>x0")` and friends — the names are already the ones
  `loader.c` looks up — instead of from symbols the generator wrote.
- The per-game `Gen/dm` tables are already produced by `splitStage` and `packageStage`
  (`shader_map.tsv`, the packages), and `HostBundle` names where upstream reads them.
- The game-data image is written by `stage 5` and has to reach `Documents/romfs.img`, which
  is what the host's `romfs_locate` reads (see `romfs-image-compatibility.md`).

## The order the port has to happen in

1. **Compile the host for `iphoneos`, outside the app.** A CI job that generates
   `Gen/src` from `Host/host/Makefile`, compiles it with the five settings above, and
   archives a static library. It does not link into the app yet. This is the step that
   tells us what the vendored tree actually needs — headers, `dm/third_party`, `dav1d`,
   `Oodle` — and it is the first thing in this project that has never been tried.

   **Running.** `Scripts/host-compile-check.py` runs as the `host` job in
   `.github/workflows/build.yml`: every source is compiled on its own, for `iphoneos` at
   iOS 26.0, with `-mcpu=apple-m1`, ARC on the `.m` files and gnu11 on the `.c` files, and
   the job prints which files compiled, which did not, and the first error in each, with the
   errors last so a truncated log still shows them.

   Two things it had to get right before the answer meant anything. **The toolchain**: the
   image's default Xcode is 16.4, whose iPhone SDK has no Metal 4 (`MTL4Compiler`,
   `MTL4ArgumentTable`), so the replay layer could not compile at all; the job now selects the
   newest Xcode installed (26.3 on this image, iOS 26.2 SDK) and prints which it used. **The
   inputs**: the game profile comes from upstream's `Host/games/game.py` for Balatro, the
   shader libraries from `Host/gfx/tools/host_msl.py`, and the decoders (`libvpx`, `dav1d`,
   `stb_vorbis`) and Vulkan headers are vendored under `Host/third_party/`, so no source is
   excluded any more.

   ccache holds the objects between runs: the directory is keyed on the Xcode version and the
   generator scripts, and ccache itself hashes each source, its headers and every flag, so a
   change misses on its own. Dispatch the workflow with `clean` to skip the cache and compare.

   The game profile is generated, not invented: `Host/games/game.py` is upstream's generator
   and `Host/games/0100CD801CE5E000/game.tsv` is Balatro's profile, so `game_profile.h` is
   the header the host's own build makes. The source list is the Makefile's wildcards taken
   from the tree rather than from `make -n`, because `make` first runs generators whose
   inputs (`dm/third_party`, `dm/gfx/tools/host_msl.py`) are not vendored.

   Four sources are not attempted and the log says why: `hle_movie.c`,
   `hle_movie_av1.c` and `hle_codec_video.c` include libvpx, dav1d and stb_vorbis, and
   `host_msl.m` includes `host_msl_gen.h`, which `dm/gfx/tools/host_msl.py` writes.
2. **Compile the Metal sources** with `ios_metal.py`'s recipe and package the `.metallib`.
3. **Link the host into the app target** and give Swift one entry point, `dm_host_start`,
   called when the app finds game code in its own `__TEXT` and an image in `Documents`.
4. **Replace `Gen/embed.S` with `getsectiondata`**, as above.
5. **Ship the game's resources** where `HostBundle` says: `dm/shader_map.tsv`, `msl/`,
   `romfs.id`, and the image in `Documents`.
6. **Raise the deployment target** to 26.0 and add `-mcpu=apple-m1` to the app target.
7. **Run Balatro on the phone** and read what the host's own log says. Until then every
   claim about running a game is a claim about code that has never executed.

Steps 1 and 2 are build engineering on CI, not on the phone, and neither changes what the
converter does. Step 3 is the one that makes the IPA a game app rather than SwitchForge.

## What must not be claimed until it is true

- That the vendored host compiles. It has not been compiled in this repository.
- That an IPA carrying it launches a game. No game has been run through any host here.
- That stage 7's shaders are translated. They are not: `dmsh_xlate` is a committed .NET
  binary upstream, and `ShaderSplitter` only extracts.
