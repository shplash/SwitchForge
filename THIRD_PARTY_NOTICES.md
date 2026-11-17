# Third-party notices

SwitchForge is licensed under MIT. This file records every third-party component
the project uses or is designed to incorporate, and the terms that apply.

## In this repository

Nothing. The app is written from scratch and links only Apple's system
frameworks (SwiftUI, Foundation, Metal, UniformTypeIdentifiers). There are no
Swift packages and no vendored libraries, which is deliberate: every dependency
would be one a sideloaded IPA has to carry.

## Researched but not incorporated

The following were cloned and read to design this project. **No code from them is
in this repository.** They are listed because the design depends on them and
because incorporating them later has licensing consequences.

| Project | Licence | How it relates |
|---|---|---|
| [seedds/nxnative](https://github.com/seedds/nxnative) | MIT | The pipeline this project targets. Its stages, flags and failure modes are the subject of `docs/technical-research.md`. |
| [zenvyzenshiro/NXNativeWindows](https://github.com/zenvyzenshiro/NXNativeWindows) | MIT (as upstream) | A fork adding a Mac-free Windows and Linux build path. Its step table is the map of which macOS tools a build actually needs. |
| [mxhm11cr/LinuxRunner](https://github.com/mxhm11cr/LinuxRunner) | GPL-3.0 | An iSH-derived ARM64 Linux userspace runtime for iOS; a candidate execution backend. |
| [imxieyi/Kernarium](https://github.com/imxieyi/Kernarium) | GPL-2.0-or-later | A user-mode Linux kernel on iOS; the other candidate execution backend. |
| [Leviidev/Henge](https://github.com/Leviidev/Henge) | GPL-2.0-or-later | An arm64 macOS VM for iOS. Evaluated and rejected for this project. |
| [SciresM/hactool](https://github.com/SciresM/hactool) | ISC | Reference implementation read for the NCA key area, ticket and section-crypto layout. No code was copied: the reader in `App/Sources/Backend/Package/` is written from the format description, and where a detail was ambiguous it tries the documented possibilities and lets the content's own hash decide. |
| [switchbrew](https://switchbrew.org) | Documentation | The format descriptions for NCA, Ticket, ExeFS and RomFS that the reader follows. |

### What incorporation would mean

- **nxnative (MIT).** MIT permits use inside an MIT work, provided the copyright
  notice and permission notice are retained. Any file copied or adapted must carry
  that notice, and the change must be recorded.
- **LinuxRunner and Kernarium (GPL).** Linking either into this app would make the
  combined work GPL, which an MIT work cannot do. They are not usable as backends
  unless this project is relicensed, and the chosen design does not need them: the
  game's code goes into the host executable as Mach-O sections, so nothing on the
  phone has to run a compiler or a Linux runtime.
- **Henge (GPL-2.0-or-later).** Rejected on technical grounds, not licensing: it
  needs JIT, needs about 43 GB for macOS, and is emulation.

## Upstream nxnative's own dependencies

nxnative documents its third-party components in
[`dm/third_party/README.md`](https://github.com/seedds/nxnative/blob/main/dm/third_party/README.md).
The ones that matter for a future on-device pipeline:

| Component | Licence | Used for |
|---|---|---|
| [Ryujinx](https://github.com/Ryujinx/Ryujinx) shader translator (`Ryujinx.Graphics.Shader`, `Ryujinx.Common`, `Spv.Generator`) | MIT | Switch GPU code → SPIR-V |
| [LibHac](https://github.com/Thealexbarney/LibHac) | MIT | Reading NSP/XCI, NCAs, layering updates |
| [SPIRV-Cross](https://github.com/KhronosGroup/SPIRV-Cross) | Apache-2.0 | SPIR-V → Metal Shading Language |
| [glslang](https://github.com/KhronosGroup/glslang) | Apache-2.0 / BSD | GLSL → SPIR-V, OpenGL games only |
| [Atmosphère](https://github.com/Atmosphere-NX/Atmosphere) | GPL-2.0 | Reference only, for kernel semantics |
| [d2r-mobile](https://github.com/jhaizhou-ops/d2r-mobile) | MIT | The native-execution approach nxnative began from |
| [MacNativeGames](https://github.com/ly05010419/MacNativeGames) | MIT | GPU widening and visibility-counter lowering |

Apache-2.0 code (SPIRV-Cross, glslang) may be combined with MIT code, but the
Apache-2.0 notices, the licence text and any `NOTICE` file must be preserved, and
modifications must be stated.

## Vendored in `Host/third_party`

The host is compiled against these, so their notices travel with the binary. Each folder
keeps its own licence file beside the sources.

| Component | Licence | Used for |
|---|---|---|
| [libvpx](https://chromium.googlesource.com/webm/libvpx) | BSD-3-Clause; `PATENTS` alongside it says what the patent grant covers | VP8 and VP9 video, `hle_movie.c` and `hle_codec_video.c` |
| [dav1d](https://code.videolan.org/videolan/dav1d) | BSD-2-Clause | AV1 video, `hle_movie_av1.c` |
| [stb_vorbis](https://github.com/nothings/stb) | MIT, or public domain where the author's dual dedication applies | Ogg Vorbis audio, `hle_movie.c` |
| [Vulkan-Headers](https://github.com/KhronosGroup/Vulkan-Headers) | Apache-2.0 | the Vulkan layer's declarations, `hle_vk.m` |

## Apple's components

| Component | Terms |
|---|---|
| iPhoneOS SDK | Apple's. Distributed only inside Xcode, under the Xcode and Apple SDKs Agreement. **Never bundled here.** A user who wants to link against it supplies it themselves. |
| Metal Developer Tools for Windows | Apple's, same agreement. Not needed by this project's design, which compiles Metal on the device instead. |
| Metal framework, SwiftUI, Foundation | System frameworks, used through the normal iOS SDK at build time. |

## Content that must never be here

No game dumps (NSP, XCI, NSZ, XCZ, NUP), no updates, no DLC, no `prod.keys`, no
`keys.txt`, no firmware, no title keys, and no extracted game assets. `.gitignore`
excludes them by name, and pull requests containing them will be rejected.
