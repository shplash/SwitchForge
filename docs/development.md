# Development

## What is here

```
SwitchForge/
  project.yml              XcodeGen manifest — the source of truth for the project
  App/Sources/
    SwitchForgeApp.swift
    Model/                 state, storage, orchestration
    Backend/               the four stage implementations that exist
    Views/                 SwiftUI
  docs/                    research, architecture, toolchain, licensing
  Scripts/                 helper scripts that run on a Mac or in CI
  .github/workflows/       build and release
```

The Xcode project is **generated**, never committed. Edit `project.yml`.

## Building

On a Mac with Xcode 16 or later and [XcodeGen](https://github.com/yonaskolb/XcodeGen):

```sh
brew install xcodegen
xcodegen generate
open SwitchForge.xcodeproj
```

The project builds unsigned on purpose (`CODE_SIGNING_ALLOWED: NO`), because the
released artefact is an unsigned IPA that a sideloading tool signs. To run on a
device from Xcode, set your team in Signing & Capabilities; that does not change
anything for the IPA.

Requirements: iOS 16.0, Swift 5.0, iPhone and iPad. Metal is required
(`UIRequiredDeviceCapabilities`), because runtime shader compilation is the one
backend component that works and it should not be offered to a device that cannot
do it.

## The parts that work, and how to exercise them

1. **Package inspection.** Import any file whose first bytes are `PFS0`, or an
   XCI with `HEAD` at 0x100, or a `NUP`. The Library shows the kind and a summary.
   A file with any other header is reported as unrecognised, never guessed at.
2. **Key file inspection.** Settings → Encryption keys → Import `prod.keys`. Only
   key *names* are stored. The summary shows the count and the highest
   `master_key_XX` generation, which is the thing that decides whether a game can
   be decrypted.
3. **Metal compilation.** Settings → Metal → Test Metal compilation. This
   compiles a small built-in MSL program with
   `MTLDevice.makeLibrary(source:options:)`, lists its functions, builds a compute
   pipeline from the kernel and reports the time in milliseconds. The same code
   path runs as the `metal` stage of a build.

## The parts that do not work

They are implemented as functions returning `.blocked` with the specific missing
component named. They are not stubs that return success. If you are tempted to
make one return `.done`, the honest thing to do instead is to make it actually
produce its output, because the next stage reads it.

## Adding a stage

`BuildPipeline.run` switches on the stage id. Add a function returning
`StageOutcome`, wire it in, and update `StageCatalog` so the UI describes it
correctly. Write output under `Builds/<job>/<stage>/` and publish it by rename, so
a kill mid-stage cannot leave a half-written file that the next stage trusts.

## Testing

There is no test target yet, which is a gap worth closing. The three testable
units are:

- `PackageInspector.inspect(url:)` — feed it synthetic headers (`PFS0` + count,
  `HEAD` at 0x100, `NUP`, garbage, an empty file, a 2-byte file) and check the
  kind and that no path crashes.
- `KeyFileInspector.inspect(url:)` — feed it a real-shaped `prod.keys`, a file
  with comments and blank lines, a file with no `=`, and a file with a high
  `master_key_1c`. Check that the value side never appears in the summary.
- `MetalCompiler.compile(source:)` — must run on a device or a simulator with
  Metal; a deliberately broken source must return an error rather than a library.

`Scripts/check-sources.sh` runs the cheap structural checks the CI relies on.

## Style

- Swift 5 language mode, no external dependencies. Every dependency in this app
  would be a dependency a sideloaded IPA has to carry, and the project's whole
  point is to avoid that.
- `@MainActor` on the model; backend work is `nonisolated` or in a detached task.
- User-facing strings say what happened and what to do next. A blocked stage's
  note names the missing component and what it would take to provide it.
- Comments explain *why*, with the evidence. "Blocked" without a reason is not
  useful to the person reading it in two months.
