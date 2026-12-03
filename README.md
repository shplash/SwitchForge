# SwitchForge

Turn your own Nintendo Switch game dumps into an installable IPA — on the iPhone
itself. No Mac, no PC, no build server, no cloud conversion.

SwitchForge is a research prototype. It reads a package, checks a key file against it,
extracts ExeFS and RomFS, and writes the game's data as a separate image. The rest of
the pipeline is incomplete and reports where it stops. **It does not yet produce a
playable IPA for a game, and it will not pretend to.**

## Current status

The active branch is `runtime/king-first-launch`; build-fix commit `a267c58` is pushed. In the latest [Build SwitchForge IPA workflow](https://github.com/shplash/SwitchForge/actions/runs/47099887767) for that commit, source checks and compilation of every vendored host source for iPhoneOS have passed; the simulator unit-test job is still running and the app build/package steps have not completed, so no IPA or test result is claimed yet. The preceding run failed before tests because the device host was pulled into the simulator build and the manifest decoder used an unavailable slice pointer; the pushed fix separates the test target and corrects decoding. The two mode-only changes to `Host/ios/tools/build_ipa.sh` and `Host/ios/tools/compile_check.py` remain preserved and are not part of the commit.

## What works, and what does not

| Step | State |
|---|---|
| Read a package (NSP, XCI, NSZ, XCZ, NUP) | runs, and ran on a real dump on a phone |
| Check a `prod.keys` file against a package | runs, names only — never values |
| Extract ExeFS and RomFS from a Program NCA | runs, and ran on a real dump on a phone |
| Read a game module (NSO), its segments and its build ID | in source, unit-tested; not yet run on a dump |
| Write the game data as a separate image | runs; no host has mounted one yet |
| Choose the base game when an update is beside it | in source, unit-tested; not yet run on a dump |
| Merge an update (BKTR patch RomFS) | not built |
| Rewrite supported NSO modules into NxNative sidecars | in source, tested on a synthetic fixture; not run on a real dump |
| Read and write the signed module index (DMMODIDX v3), and load modules from it | the converter writes the v3 index and gate table into the reserved sections; Play accepts v3; the generated index opens through the real C adapter; not yet run on a device |
| Bind rewritten modules into a signed executable and boot them | source and tests are present; iPhoneOS vendored-host compilation passed in run `47099887767`; simulator tests and IPA build remain in progress |
| Bind a packaged build to its embedded modules, section hashes and RomFS identity | manifest and Play preflight are in source; validation tests are included in the still-running simulator suite |
| Run the opt-in King build-specific diagnostic probe and boot gate | in source; no current King probe or device execution is verified |
| Translate shaders, build and package a converted game IPA | not built |

The next piece of work is on `runtime/king-first-launch`: a signed index that tells
the vendored NxNative loader where each module's packed pieces live, so the loader's
existing mapping, gate and relocation code can stay the only implementation. The
converter writes that index: `EmbedPlanner` builds the 64-byte header, 144-byte
module records and 40-byte piece records from the rewriter's fixups and gate table, and
`BuildPipeline.linkStage` places them and the `DMMGTAB0` gate records into
`__TEXT,__dmcode` and `__TEXT,__dmmeta`. The built app's Play preflight accepts a v3
index and hands the modules to `Host/host/loader.c`, which fills each `module_t`, maps
the pieces and registers the gates. The app/test build and manifest decoder are being
validated by the in-progress CI run above; even a successful build will not prove
section lookup, mapping, first frame or King gameplay on an iPhone.
[handover/ACTIVE.md](handover/ACTIVE.md) has the checkpoint and next actions; the
architecture is
[handover/DMMODIDX-v3-revised-design.md](handover/DMMODIDX-v3-revised-design.md).

Two titles have been through the first five steps on a physical iPhone: *The King is
Watching* and *Balatro (0100CD801CE5E000, v0)* — this paragraph said "one title" until
it was wrong. Nothing else has. [docs/handover.md](docs/handover.md) records exactly
what was proven, on what device, and what was not.

## Your dumps and keys stay yours

- You supply your own legally obtained game dumps and your own `prod.keys`.
- This repository contains **no game content, no keys and no game assets**, and the app
  never uploads either. The key file is read on the device, and only key *names* are ever
  recorded in a log.
- Nothing is decrypted on a server: the app does the work on the phone.
- The app is not affiliated with Nintendo or Apple. Switch is a trademark of Nintendo.

## Requirements

- iOS or iPadOS 26.0 or newer, on a supported arm64 device.
- Your own game dump (`.nsp`, `.xci`, `.nsz`, `.xcz` or `.nup`) and your own
  `prod.keys`.
- A sideloading tool to install the app, such as SideStore, AltStore or LiveContainer.

## Install

Download the IPA from [Releases](https://github.com/shplash/SwitchForge/releases) and
sideload it. If your sideloader offers **Increased Memory Limit**, turn it on: a large
game's RomFS will otherwise be killed part-way through.

Then, in the app: import your key file in Settings, import a game, and run a build. The
build log records every step as it happens, and the diagnostics report is what to attach
to a bug report.

## Honest limitations

- **No IPA for a game yet.** The steps after the game-data image do not produce a playable app.
- **The executable gate is half proven.** Whether iOS will load an app whose bytes
  were changed after linking decides whether the product can exist. The route now
  used reserves a section inside `__TEXT` before the executable is linked and writes
  into it afterwards, so the executable keeps the one segment with execute permission
  Apple allows; CI proves the rewritten bundle re-signs and passes
  `codesign --verify --deep --strict` (`valid on disk`, `satisfies its Designated
  Requirement`) with the segment and load-command counts unchanged. What is left is
  the device: a test app, `SwitchForge-machotest`, is built for that check and **has
  never been sideloaded**. The earlier route appended a second executable segment and
  strict verification refused it twice, for a reason that was never established. See
  [docs/executable-generation.md](docs/executable-generation.md).
- **Two titles, one device.** No update, DLC, XCI, NSZ or XCZ has been through the whole
  extraction half.
- **Merging an update is not implemented.** An update's RomFS is a patch over the base
  game, not a filesystem, so it cannot simply be extracted; an update-only folder is
  reported as exactly that, and the base game is chosen when both are present.
- **A game holding two files whose names differ only in case cannot be extracted yet.**
  It is refused rather than silently losing one file.
- **Nothing is a substitute for a device test.** CI compiles the app and runs the unit
  tests; only a phone proves the app.

## Documentation

- [docs/readme-full.md](docs/readme-full.md) — the long version: what it is, why it is
  built this way, and what upstream does.
- [docs/handover.md](docs/handover.md) — where the repository actually stands, the
  evidence behind each claim, and the next action in order.
- [docs/compatibility.md](docs/compatibility.md) — the per-stage honest table.
- [docs/architecture.md](docs/architecture.md) — how the stages fit together.
- [docs/roadmap.md](docs/roadmap.md) — the order of work.
- [docs/executable-generation.md](docs/executable-generation.md) — the gate in full.
- [docs/troubleshooting.md](docs/troubleshooting.md) — what to look at when a build stops.
- [handover/ACTIVE.md](handover/ACTIVE.md) — current embedded-module work, design status and evidence.
- [handover/DMMODIDX-v3-revised-design.md](handover/DMMODIDX-v3-revised-design.md) — the signed module index architecture and its blockers.

## Building

The app is generated from `project.yml` with `xcodegen` and built with Xcode. CI runs
`Scripts/check-sources.sh`, compiles the app, runs the unit tests on a simulator, and
attaches the IPA to a draft release. It also runs `Scripts/check-module-index.sh` and
`Scripts/check-module-layout.sh` for the embedded module formats.

## Licence

MIT. See [LICENSE](LICENSE) and [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
