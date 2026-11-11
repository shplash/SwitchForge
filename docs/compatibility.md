# Compatibility

What this app can do today, per stage, and what it would take to move each one
forward. This is the document to read before believing any claim about the
project.

## Stages

| Stage | State | What is missing |
|---|---|---|
| Read package headers (NSP, XCI, NSZ, XCZ, NUP) | **Works** | NSZ and XCZ are reported as NSP and XCI respectively, because their headers are unchanged; telling them apart needs a member read |
| Summarise `prod.keys` | **Works** | — |
| Check keys against a package | Not built | Needs an NCA header reader |
| Decrypt and extract (ExeFS, RomFS) | Not built | A native NCA reader, or `nx_extract` for ARM64 |
| Rewrite modules | Not built | Upstream's rewriter plus a game profile |
| Split and translate shaders | Not built | Upstream's splitter, the Ryujinx translator, SPIRV-Cross |
| Compile MSL on device | **Works** (self-test program) | Real translated shaders have not been tried |
| Link the app executable | **Blocked** | A linker and the iPhoneOS SDK on iOS |
| Package and sign the IPA | Not built | Depends on the linker |
| Split data archive | Not built | Depends on extraction |

## Games

No game has been built with this app, because the pipeline stops at extraction.
The games nxnative supports are listed in its own
[games table](https://github.com/seedds/nxnative/blob/main/dm/games/README.md);
this project has not verified any of them and will not claim otherwise until it
has produced an IPA for one.

The hardware nxnative targets is a useful floor to inherit: an **A17 Pro or
later iPhone**, or an **M1 or later iPad**, on **iOS 26 or later**. The reason is
the games' BC-compressed textures, which older GPUs cannot read. This app's
deployment target is iOS 16 because the app itself is harmless there, but a build
on older hardware would produce something the game cannot run on.

## What "works" means here

- **Works** means the code runs, produces its output, and the app reports what it
  produced. For the Metal stage that means: a library came back, its functions
  were listed, a pipeline was built from the kernel, and the time was recorded.
- **Blocked** means the code returns a reason instead of an output. The build
  stops there rather than continuing to a stage that would read the missing
  output.
- **Not built** and **Blocked** are the same thing from the user's side; the
  difference is only whether the note is written as a plan or as an obstacle.

## Honest expectations

If the linker question in `docs/toolchain.md` is answered well, the remaining work
is large but ordinary: port three Python stages, build two NativeAOT binaries for
ARM64 Linux, write the on-device Metal cache, and write the packager. If it is
answered badly, the project's honest scope is a shader-compilation and inspection
tool rather than a build machine, and saying so early is better than shipping a
button that never finishes.
