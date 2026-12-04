# Third-party notices

SwitchForge is licensed under MIT. This file records third-party components and their terms.

## NxNative

[seedds/nxnative](https://github.com/seedds/nxnative) is vendored in `Host/`. The
pre-sign Swift stub emitter in `App/Sources/Backend/Package/NxNativeStubs.swift`
adapts the gate and thread-slot ABI from `dm/tools/patch_nso.py` and `nso_asm.py`
at `a2b819fd787a7370776edce5936e6a9577961150`. The Swift port narrows the scope to
fixed system-register/SVC encodings and adds checked ranges. The diagnostic Swift
emitter does not depend on Python or Capstone; the complete native producer below
statically links Capstone.

MIT License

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

## Native x18 producer

The statically linked `Producer` library calls the MIT-licensed `ibuilder-rewrite`,
`ibuilder-a64` and `ibuilder-nso` crates from
[Absenti/iBuilder](https://github.com/Absenti/iBuilder) at
`5b8d815c0b4accc63c4591e141caa2b667b31421`. These are the callable Rust port of
NxNative's producer, not iBuilder's application, signing or runtime framework.
`LICENSE-iBuilder.txt` preserves its MIT licence and copyright. The upstream
NxNative attribution and all linked dependency licence texts, including Capstone's
BSD and LLVM notices, are bundled in `THIRD_PARTY_LICENSES.txt`. Dependency versions
and checksums are fixed in `Producer/Cargo.lock`. Swift serializes already-validated
NSO images; the wrapper chooses one worker, disables external game profiles, catches
producer failures and preserves all output sidecars.

## Researched but not incorporated

| Project | Licence | How it relates |
|---|---|---|
| [zenvyzenshiro/NXNativeWindows](https://github.com/zenvyzenshiro/NXNativeWindows) | MIT (as upstream) | A fork adding a Mac-free Windows and Linux build path. Its step table maps which macOS tools a build needs. |
| [mxhm11cr/LinuxRunner](https://github.com/mxhm11cr/LinuxRunner) | GPL-3.0 | An iSH-derived ARM64 Linux userspace runtime for iOS; a candidate execution backend. |
| [imxieyi/Kernarium](https://github.com/imxieyi/Kernarium) | GPL-2.0-or-later | A user-mode Linux kernel for iOS; another candidate execution backend. |
| [Leviidev/Henge](https://github.com/Leviidev/Henge) | GPL-2.0-or-later | An arm64 macOS VM for iOS. Rejected: it needs JIT, needs about 43 GB for macOS, and is emulation. |
| [SciresM/hactool](https://github.com/SciresM/hactool) | ISC | Reference for NCA key areas, tickets and section crypto. The Swift reader was written from the format descriptions. |
| [switchbrew](https://switchbrew.org) | Documentation | The format descriptions for NCA, Ticket, ExeFS and RomFS that the reader follows. |

LinuxRunner and Kernarium are not used: linking them would impose GPL terms on
the combined work, and the pre-signed embedded code path does not need them.

## Upstream NxNative's dependencies

NxNative documents its third-party components in
[`dm/third_party/README.md`](https://github.com/seedds/nxnative/blob/main/dm/third_party/README.md).
The ones relevant to a future on-device pipeline:

| Component | Licence | Used for |
|---|---|---|
| [Ryujinx](https://github.com/Ryujinx/Ryujinx) shader translator (`Ryujinx.Graphics.Shader`, `Ryujinx.Common`, `Spv.Generator`) | MIT | Switch GPU code → SPIR-V |
| [LibHac](https://github.com/Thealexbarney/LibHac) | MIT | Reading NSP/XCI, NCAs, layering updates |
| [SPIRV-Cross](https://github.com/KhronosGroup/SPIRV-Cross) | Apache-2.0 | SPIR-V → Metal Shading Language |
| [glslang](https://github.com/KhronosGroup/glslang) | Apache-2.0 / BSD | GLSL → SPIR-V, OpenGL games only |
| [Atmosphère](https://github.com/Atmosphere-NX/Atmosphere) | GPL-2.0 | Reference only, for kernel semantics |
| [d2r-mobile](https://github.com/jhaizhou-ops/d2r-mobile) | MIT | The native-execution approach NxNative began from |
| [MacNativeGames](https://github.com/ly05010419/MacNativeGames) | MIT | GPU widening and visibility-counter lowering |

Apache-2.0 code (SPIRV-Cross, glslang) may be combined with MIT code, but its
notices, licence text and any `NOTICE` file must be preserved, and modifications
must be stated.

## Vendored in `Host/third_party`

The host is compiled against these, so their notices travel with the binary.
Each folder keeps its own licence file beside the sources.

| Component | Licence | Used for |
|---|---|---|
| [libvpx](https://chromium.googlesource.com/webm/libvpx) | BSD-3-Clause; see `PATENTS` for the patent grant | VP8 and VP9 video, `hle_movie.c` and `hle_codec_video.c` |
| [dav1d](https://code.videolan.org/videolan/dav1d) | BSD-2-Clause | AV1 video, `hle_movie_av1.c` |
| [stb_vorbis](https://github.com/nothings/stb) | MIT, or public domain where the dual dedication applies | Ogg Vorbis audio, `hle_movie.c` |
| [Vulkan-Headers](https://github.com/KhronosGroup/Vulkan-Headers) | Apache-2.0 | Vulkan declarations, `hle_vk.m` |

## Apple's components

| Component | Terms |
|---|---|
| iPhoneOS SDK | Delivered with Xcode under Apple's Xcode and SDKs Agreement. Never bundled here. |
| Metal Developer Tools for Windows | Apple's, under the same agreement. Not required. |
| Metal framework, SwiftUI, Foundation | System frameworks, used through the normal iOS SDK at build time. |

## Content that must never be here

No game dumps (NSP, XCI, NSZ, XCZ, NUP), updates, DLC, `prod.keys`, `keys.txt`,
firmware, title keys, certificates, or extracted game assets. `.gitignore`
excludes private content by name; do not upload it to issues, CI or artifacts.
