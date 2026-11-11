# Toolchain

What an on-device conversion would need, which pieces exist, and which do not.
This document is a working list of the unknowns, not a promise.

## The dependencies, and where each one stands

| Component | Needed for | State |
|---|---|---|
| Python 3.12+ | `shader_split.py`, `build_ipa_from_nsp.py` and the rest of the pipeline | Runs in LinuxRunner's distributions; untested here for these specific scripts |
| .NET 10 | Only to *build* the NativeAOT tools; the shipped tools need no runtime | Not needed at run time, if the NativeAOT binaries are used |
| `nx_extract` (LibHac, NativeAOT) | Reading NSP/XCI and layering updates, if a native reader is ever not enough | Not needed for ExeFS: `App/Sources/Backend/Package/` reads it natively. ARM64 Linux build not produced yet |
| `dmsh_xlate` (Ryujinx translator, NativeAOT) | Switch GPU code → SPIR-V | ARM64 Linux build not produced yet |
| SPIRV-Cross | SPIR-V → MSL | Builds from source with CMake on ARM64 Linux |
| glslang | GLSL → SPIR-V, for OpenGL games only | Builds from source; not needed for NVN games |
| zstd | Decompressing `.zs` and zstd frames | Present in every distribution's repositories |
| lz4, capstone, fonttools, nsz, zbic, backports.zstd | Python-side dependencies | Pure Python or have ARM64 wheels |
| clang, `ld64.lld` | Linking the app executable | LLVM's ARM64 Linux release contains both; `ld64.lld` emits Mach-O on any host |
| iPhoneOS SDK | Headers and libraries to link against | **Cannot be bundled.** The user must supply it under Apple's terms |
| Metal compiler | Compiling MSL | **Not needed** if shaders are compiled on device with `makeLibrary(source:)` |

## The three unknowns, in order of importance

### 1. Can `clang` and `ld64.lld` link an iOS app inside an on-device Linux runtime?

This is the question that decides the project. The pieces that make it plausible:

- LLVM's Linux ARM64 release tarballs include `clang` and `ld64.lld`.
- `ld64.lld` is a Mach-O linker and does not care what OS it runs on.
- `win/build_app.py` shows exactly what the link needs to do, and it is a
  straightforward `clang -target arm64-apple-ios26.0 -isysroot <sdk> … -fuse-ld=…`
  invocation with a list of object files.
- LinuxRunner runs real, large programs — VS Code, Blender, Firefox — so an
  emulated `clang` is not obviously impossible, only slow.

The pieces that make it doubtful:

- `clang` is one of the largest C++ programs in existence, and it would run under
  instruction emulation unless JIT is enabled.
- The iPhoneOS SDK is a large tree of headers, `.tbd` stubs and libraries; how
  well the runtime's filesystem layer copes with it is untested.
- Even if it links, the result has to be packed into a `Payload/` and ad-hoc
  signed with `codesign` — which is another macOS tool. `ld64.lld` can emit an
  ad-hoc signature with `-adhoc_codesign`; this needs checking.

**Next experiment:** inside LinuxRunner, with an ARM64 Debian root and an LLVM
ARM64 release unpacked, run `ld64.lld --version`, then link a trivial
`arm64-apple-ios` object built by `clang -target arm64-apple-ios16.0` with no SDK
at all (a freestanding `_start` that just returns). If a Mach-O executable comes
out and `file` identifies it as `Mach-O 64-bit arm64`, the linker works under
emulation and the rest of the question is the SDK. That single test is worth more
than any amount of further reading.

### 2. Can the NativeAOT tools be rebuilt for ARM64 Linux?

`nx_extract` and `dmsh_xlate` are committed as NativeAOT executables because
upstream's users kept failing to get a .NET runtime working. NativeAOT can target
`linux-arm64`, so this is a build-configuration question rather than a research
question: publish the same sources with `-r linux-arm64`.

Two things to check:

- Ryujinx's translator and LibHac must compile under `linux-arm64`. They are
  managed libraries with no native dependencies in the paths nxnative uses, so
  this is likely but unverified.
- NativeAOT binaries are large (about 1.4 MB of history per rebuild, per
  upstream's notes) and must be distributed outside the IPA. That is what the
  toolchain download design in `docs/architecture.md` is for.

### 3. Does the on-device Metal path hold up on real shaders?

`makeLibrary(source:options:)` is proven to work on device by nxnative's own
history (about 50 ms per library). What is unproven is:

- Whether a *translated* shader — thousands of lines, deep nesting, spirv-cross's
  helper templates — compiles within a sensible time and memory budget.
- How often `-fbracket-depth` is actually needed across a real game's shaders.
- Whether the `-fwrapv` exposure produces visible errors in more than the one
  shader upstream found.

**Next experiment:** take a handful of MSL files from a game's offline build
(they are readable text), bundle them as test resources and compile them through
`MetalCompiler` on a device, recording time, memory and failures. That is a small,
safe, high-information test and it is the reason `MetalCompiler` is written to
report timings rather than just success.

## Distribution of the toolchain

Deliberately not decided yet, but the constraints are:

- Nothing proprietary goes in a GitHub release. No SDK, no Metal toolchain, no
  game files, no keys.
- A toolchain is tens to hundreds of megabytes; it does not belong inside the
  IPA.
- Whatever is downloaded must be checksummed and its size checked before use, and
  a partial download must be resumable or discardable — `win/LINUX.md` warns
  about 14 GB of tools and Arceus's 12 GB work folder, and iOS will kill an app
  long before either finishes unattended.

The shape that follows: a small manifest in the repository listing each component
with a URL and a SHA-256, downloaded by the app into `Documents/SwitchForge/Cache`
on first use, verified, and reported in Storage. None of that is built yet.
