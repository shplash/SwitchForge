# Embedded module loading

## Current task — 2026-12-04 probe ladder
Branch `runtime/king-first-launch`, starting revision `703f61a`. User authorises a separate commit/push per numbered item: report metadata/run pairing, isolated CTR rewrite-stub/gate rung 2, real-module ordinary-x18 audit and fail-closed handling, exact/max remap protection checks, then an ordered real-init gap list. Wait for final revision app CI and record its SHA/run ID. Preserve unrelated mode-only script changes and prior handover history; no README edits, game/key uploads, paid assessors or device control. New rungs are unverified until their own CI/device evidence exists.

### Device evidence supplied by user — 2026-12-04
Two device runs of the **one-instruction King leaf** (`subsdk1 + 0x336c50`, returns 1; the return instruction is not counted as useful work), installed via Feather using the user's Apple signing on an iPhone 15 Pro with no JIT tools:
- `01:25:24Z`: Stage B PASS, returned 1.
- `01:40:05Z`: Stage B PASS, returned 1, after force-quit and cold relaunch between the two runs.
- Reported protections in both: text current/max RX/RX, data RW/0x7, key R/0x7.
- `01:30:39Z`: lone Stage A was Run without Continue, **not** a third execution or failure.
Evidence authority is the user's device-log report in this conversation; raw device logs, exact app version/build, and iOS version were not supplied here. These passes establish only that leaf on this device/signing path, **not King startup**, generated-stub/gate execution, SDK bootstrap, imports, SVC coverage or gameplay. Older statements below that no King instruction/device run exists are historical and superseded only for this tightly bounded leaf.

## Status
Published baseline: `runtime/embedded-modules` at `199a27bc3adb313751aff2cc48ed1690b28a954d`. `runtime/king-first-launch` is published through `29fb97097daf98bd7493777dd590367549757915` and tracks origin. The current worktree contains the uncommitted manifest/probe hardening and project-target fixes listed below, plus two preserved mode-only script changes. The last IPA workflow (`47084470691`) passed source checks and vendored-host compilation but failed before tests on the former Swift slice-pointer error and simulator ARM64 assembly pull-in. No actual King module or iPhone run has succeeded.

## Implementation checkpoint
- The index codec (`ModuleIndexV3.h/.c`, `ModuleIndexV3Write.h/.c`) and the gate codec (`ModuleGateTable.h/.c`) are in source and checked in CI: 69 codec checks.
- The loader's index source (`Host/host/module_source.h/.c`) and its hooks in `Host/host/loader.c` fill `module_t`, map the packed pieces and register the gates through the vendored `gate_register`. `Host/host/main.c` takes the module list from the index. `relocate` validates RELA/JMPREL targets, symbol indices and every `DT_RELR` slot against the writable image before writing anything, for index-loaded modules only.
- **The producer is in source and its output is consumed.** `EmbedPlanner` parses the NxNative fixups and `.gates.tsv`, and `embed` returns a v3 payload plus a `DMMGTAB0` table when every module carries those fields; a legacy rewrite keeps the v1/v2 payload. `BuildPipeline.linkStage` reads `rewrite-nxnative/` when the converter staged it, takes its module order from `NSORewriteArtifacts.moduleNames` (so `subsdk*` modules are no longer dropped), and writes `__dmcode` then `__dmmeta` through `MachOWriter.write`. `ConverterPipeline` no longer skips the link stage. `ExecutableReservation.c` reserves both `__TEXT,__dmcode` and `__TEXT,__dmmeta`.
- `HostRuntime.prepare` uses `sf_loaded_module_index_summary`: no index boots as before, v3 is validated (index and gate table) and boots, v1/v2 is refused with its version in the message.
- **A segment-space gap is now legal in v3.** A module's bss does not travel in the section: the data piece ends at the initialized image and the patch piece follows it in the section, with `patchDelta` still the guest offset. The reader requires `file_image_len == text+data`, `patchDelta >= file_image_len`, and no overlap; the loader maps the patch at the guest offset and bounds the key page against the mapped size before reserving anything. Sparse packing is necessary for large BSS, including the historical roughly 277 MB Balatro measurement; that is not a fresh game test or proof that the current producer supports its negative/front-patch layout.
- Validation tightened after the Minis audit: thread-slot indices are bounded by the key page (`< 0x800`), counter gate destinations by the rewriter's range (`<= 28`), the reader requires `file_image_len <= image_size` and the key page inside `image_size`, an absent `.gates.tsv` is now refused for a module the fixups mark as v3 (an empty one states zero gates), and a nonblank gate row with fewer than four fields is an error.
- Verification: `Scripts/check-module-index.sh` runs the codec, the module-source fixture and the producer→adapter fixture (`13 checks`); `App/Tests/EmbedPlannerV3Tests.swift` checks the produced records byte for byte and is now compiled and run by `build.yml`.
- The synthetic signed production-path fixture now passes in GitHub Actions on native arm64 macOS and executes its controlled ARM64 leaf, returning `0x51a7`. This is not King code. The current host remains Alpine/Linux and cannot run Swift/XCTest, `codesign` or Darwin mapping locally; no iPhone installation or device test has been performed.

## Converter checkpoint
- `NSORewriteArtifacts.stage` publishes `.patched.bin`, `.fixups.tsv` and `.gates.tsv` per module in one rename, and refuses a partial set. The link stage consumes them.
- Stubs cover SVC, CNTPCT/CNTVCT, TLS/TLR, including the virtual x18 slot. `65c9dc5` fixes the ADD/SUB immediate encoding so spilling TLS/TLR stubs reserve 32 bytes, rather than two. Regression tests decode the frame size and bound every spill within it. Apple ARM64 does have a 128-byte red zone; it did not make the old two-byte adjustment valid. The producer checks branch and ADRP reach and refuses unsupported register forms. Full generated-stub execution and register preservation remain unverified.
- CTR_EL0 reads are rewritten to the full model-based Cortex-A57 profile `0x8444C004`, including virtual x18-slot storage and XZR→NOP. The existing sanitized SDK artifact has `MRS X9, CTR_EL0` at `0x13bb64` (DminLine consumer) and `0x147034` (IminLine consumer); both consumer sequences, MOVZ/MOVK encodings, destinations, branch-backs, x18 ADRP targets, 4-KiB page crossing and front-patch case are covered by the passing XCTest suite. This profile is model-based, not measured on Switch silicon or iPhone. The CTR stubs themselves have not been executed; only a separate synthetic return-value leaf has run.

## Verification
- At exact commit `24417f2e8105443f8e516790fba0040d5094989e`, GitHub run `46963938044` passed the complete app suite (**601 tests, zero failures**), iOS app build and IPA packaging; run `46963938054` passed source/C checks, iPhoneOS/Darwin mapping checks, and the signed production v3 loader fixture on macOS 15 ARM64 / Xcode 26.3. The fixture mapped synthetic `rtld` and `main`, verified private anonymous W-copy equality and current protections, and executed only its controlled `0x51a7` ARM64 leaf. It did not execute King code or prove iPhone behavior. Targeted NSO workflow `46955926967` on `1cee0c9` passed all 14 rewriter tests; those same tests are included in the later 601-test suite.
- Runtime evidence: `/var/minis/shared/switchforge-king-20261202/evidence/final-validation/indexed-loader-success-artifact/switchforge-indexed-loader.NJOg8C/runtime.log`; exact passing run metadata and XCTest log are in the same `final-validation/` directory. The runtime log shows the prior COW probe returning `current=max=0x5` (RX, missing RW), then W-copy to private-aliased anonymous regions, RX remaps and no current RWX mapping; the fixture ends with `PASS` and return `0x51a7`.
- Historical baseline at `65c9dc5a1f4a1660c806e2443cd2de9162a1ea5c`: runs `46838289501`, `46838289520`, `46838289527` passed; app suite was **584 tests** at that older revision. Do not conflate this with the current 601-test result.
- Downloaded artifact `15584415036`, build 235: ZIP CRCs, arm64 `MH_EXECUTE`, executable mode 0755, LC_MAIN, embedded signature-blob presence and CodeResources plist checked. SHA-256: `7c5c918d4426e39e5ac5497223fe20c5339e189c7a5fd8ea6c865e0c4e27bc07`. Both reserved sections are zero-filled: this is a base app, not an indexed game build. Cryptographic signature/resource seals, provisioning, Apple trust, installation and runtime are not established by those structural checks. The `__dmcode` reservation remains 32 MiB.
- [Check embedded module layout](https://github.com/shplash/SwitchForge/actions/workflows/module-index.yml): source checks, the v1/v2 index check, the v3 codec, the module-source fixture, the producer fixture, layout checks, the `iphoneos` compile of the module sources and a signed arm64 module mapping.
- [Check NSO rewrite ABI](https://github.com/shplash/SwitchForge/actions/workflows/nso-rewriter.yml): the Swift rewriter tests (including SP discipline and stub slot checks) and the signed arm64 loader fixture.
- [Build SwitchForge IPA](https://github.com/shplash/SwitchForge/actions/workflows/build.yml): the app build, the unit tests, the signed `iphoneos` app and the packaged IPA.
- No device has run an indexed build, and no actual King guest instruction has executed. The only mapped guest-code execution is the synthetic `0x51a7` fixture leaf on macOS ARM64.

## Independent audit findings (Minis, `minis-research.md`)
- **SF-APP-001:** resolved — `HostRuntime.prepare` dispatches on the version and accepts a validated v3 index.
- **SF-IDX-002:** resolved — reader, writer and producer bound the index by `0x800`; boundary tests accept `0x7ff` and reject `0x800`.
- **SF-GATE-003:** resolved — the codec and the producer reject a counter argument above 28.
- **SF-MAP-004:** partly resolved — the reader bounds `file_image_len` and the key page against `image_size`, and the mapper checks the key page against its actual mapped size before `vm_allocate`/`vm_remap`. The oversized positive-image example is accepted-but-unloadable, not a demonstrated out-of-bounds write. Positive records with an extra fourth piece, unchecked front-reservation addition, and key-page overlap/protection remain source-level hardening gaps; their runtime consequences are untested. Normal producer output is more constrained.
- **SF-PROD-005/006:** fixed in source — `7e2b05d` adds the missing initial 0x3000 gap so module zero's bytes start at their declared 0x4000 section offset; existing end padding had already realigned later modules. Regression tests compare both modules' text pages and verify the initial gap is zero. Data-page rounding and decimal thread-slot parsing remain in place. The producer-to-C-adapter fixture is not a production mapper test.
- **SF-PROD-007:** resolved — the link stage no longer hard-codes `main`, `rtld`, `sdk`; the indexed path uses the converter's module list, `subsdk*` included.
- **SF-PROD-008:** resolved — an absent gate sidecar is refused and a nonblank short row is an error.
- **SF-BUILD-010:** resolved — `build.yml` now runs on this branch, so the four Swift files are compiled and their tests run.

## King runtime follow-up — 2026-12-02

### King artifact geometry and producer fix
The original conversion log (run **08:28:13–08:28:30 UTC**) confirms the content pipeline completed; it did not report per-module scalar geometry. The subsequently preserved build `5F4CE03F-AC1D-4FA6-A7AE-E73AEE473640` artifacts showed that `subsdk0` and `subsdk1` legitimately have zero-length trailing patches, zero gates, `PATCH_OFF == image_size`, and bounded BSS/key-slot pages. Their guest `DATA_OFF` values are 4-KiB aligned but not all 16-KiB aligned. Details and artifact hashes: `/var/minis/shared/switchforge-king-20261202/reports/build-5F4CE03F-empty-patches.md` and the selected artifact manifest beside it.

The earlier producer and v3-reader rejections are now addressed in source: the planner accepts a canonical empty trailing patch without fabricating bytes or changing true guest offsets; the C parser allows zero length only for the bounded trailing kind-3 descriptor; and the loader skips an empty patch remap. Producer, parser, module-source, and fixture regressions pass. This proves acceptance of the serialized representation, not execution of any King module. No conversion pipeline was rerun and no keys were opened.

The independent producer review found no concrete defect in its scoped acceptance changes. Real King artifacts provide geometry evidence, but no current indexed King build/IPA or actual King instruction execution exists yet.

### Signed production-loader fixture
`Scripts/check-indexed-loader.sh` builds and ad-hoc signs a two-module synthetic v3 image (`rtld` with an empty patch, then gated `main`) through the real rewriter staging, `EmbedPlanner.read/embed`, `MachOWriter.write`, signed-section reader, and production `load_modules`/`map_index_image` path. It verifies copy bytes (accounting for the fixture's RELATIVE relocation), actual source/target VM ranges, exact current protections, key-page RO, BSS, gates, signed RX remaps and the no-current-W+X invariant.

At exact commit `24417f2`, run `46963938054` passed on macOS 15.8.2 ARM64 (Darwin 24.6, Xcode 26.3, 16-KiB pages); ad-hoc codesign strict verification passed. The runtime log shows signed source RX `current=max=0x5`; the COW probe returned `kr=0` but still `current=max=0x5`, lacking required RW `0x3`. The new W path copied `0x4000`/`0x8000` bytes into anonymous private-aliased regions (`share_mode=6`, no external pager), with equality checks passing. Text/patch targets were RX `0x5`, copied W/BSS RW `0x3`, and key pages R `0x1`; no current mapping was RWX. The controlled synthetic leaf executed at the mapped address and returned `0x51a7`. Exact output is at `evidence/final-validation/indexed-loader-success-artifact/switchforge-indexed-loader.NJOg8C/runtime.log`.

The fixture's first two executions caught its own incorrect relocation comparison and an overstrict expectation of `SM_PRIVATE` rather than Apple's observed `SM_PRIVATE_ALIASED`; both assertions were corrected without relaxing current protection/W^X checks. The final Darwin execution passed. This validates the synthetic production loader, not actual King code or iOS behavior.

### Other blockers
The preserved, guest-layout `sdk.patched.bin` has `MRS X9, CTR_EL0` at `0x13bb64` and `0x147034`. The first consumer extracts DminLine and the second IminLine; the complete model-based profile and both consumer sequences now have passing regressions. This does not establish that CTR stub execution or cache-maintenance behavior has run on device.

A read-only source review found King’s logged **75.2 MB `game.win`** exceeds the scanner’s **64 MiB** per-file limit (`BuildPipeline.swift:1022, 1069–1082`). The inspected archive dispatch has no GameMaker-specific parser (`EngineArchive.swift:86–124`; `ShaderSplitter.swift:344–377`). This establishes an input-coverage gap only; it does **not** prove whether the game contains shaders or where they live.

The completed key/signing audit is `shared/switchforge-king-20261202/key-signing-audit.md`. The conversion log confirms successful key use for this run; the runtime loader’s `pthread_key_t` slots are not `prod.keys`. Inspected GitHub IPA jobs are ad-hoc signed; Apple production identity/provisioning and device install remain unverified. The packager omits game data, and the separately installed host’s Documents is not the converter app’s Documents. No key, signing or provisioning configuration was changed.

The existing header-recovery path (`BuildPipeline.swift:1329–1363`, `MachO.swift:649–678`) only recovers a named `MH_DYLIB` if it contains `LC_MAIN`, changing only the 4-byte file-type field, then reparses/validates as `MH_EXECUTE` and requires `__TEXT,__dmcode`. `MachOTests.swift:560–618` verifies these predicates against synthetic files. This establishes implementation/test behavior, not that a real sideloader-transformed binary preserves all dyld-required semantics or that the result launches on iOS. No transformed King IPA or device/dyld test is available; safety and launchability remain unverified.

## Game/build association and manifest workflow

The Library only displays games imported through `AppModel.importGame(from:)`. A pre-built IPA that contains embedded King code but no imported game record shows an empty Library — this is expected, not a defect. The intended workflow is: import game source → build → install IPA → Play.

### Installed game manifest
`App/Sources/Backend/Host/InstalledGame.swift` defines `InstalledGameManifest`, a JSON document (`switchforge-game.json`) written into the IPA bundle during `BuildPipeline.packageStage`. It records:
- `gameID`, `titleID`, `name`, `version`, `buildID` from the imported game record
- `modules` (name + buildID for each of the five embedded modules)
- `gateCount` (108 for King)
- `codeSHA256` / `gateSHA256` — SHA-256 of the full reserved `__TEXT,__dmcode` and `__TEXT,__dmmeta` sections
- `romFSIdentity` — the `DMROMFSID1` identity line of the game-data image

`AppModel.load()` reads the manifest from `Bundle.main.bundleURL` into `installedGame`. `LibraryView.Play` calls `HostRuntime.prepare(game: manifest)` only when `manifest.gameID == current.id`.

### HostRuntime.prepare(game:)
Replaces the old unconditional auto-probe hook. Validates, before calling `dm_ios_main`:
1. The embedded index is v3
2. Module names and build IDs match the manifest, in order
3. Gate count matches the manifest
4. Full reserved `__TEXT,__dmcode` SHA-256 matches `codeSHA256`
5. Full reserved `__TEXT,__dmmeta` SHA-256 matches `gateSHA256`
6. `Documents/romfs.img` identity matches `romFSIdentity`

On any failure, returns `false` with `gameFilesMessage` set. Does not call `dm_host_preload_wait` on `@MainActor`. The old `recordIndexedProbeLaunch()` auto-probe and `sf_loaded_module_code_section_size()` have been removed.

### King diagnostic probe (Phase 2)
`dm_king_indexed_probe` in `Host/host/loader.c` previously had no call site. It is now wired through `dm_king_probe_precall()` / `dm_king_probe_execute()` / `dm_king_probe_finalize()` in `App/Sources/Host/EmbeddedModules.c`, invoked from `HostRuntime.prepare(game:)` when diagnostic mode is opted in.

Diagnostic mode is enabled by either:
- `DM_KING_PROBE=1` in the process environment, or
- `Documents/king-probe.enable` marker file (works on sideloaded iPhone without launch arguments)

When enabled:
1. Boot gate is set (`king_diagnostic_set_block(1)`) to prevent `front_ios_boot()` from starting `dm_main()`
2. `dm_ios_main()` is called to initialise the host environment (starts preload thread)
3. `dm_host_preload_wait()` waits for module preloading to complete
4. `dm_king_probe_precall()` runs all pre-call validation checks
5. Stage A is written to `Documents/king-probe.txt` with fsync (crash-resilient pre-call record)
6. `dm_king_probe_execute()` calls the actual mapped guest function at `subsdk1 + 0x336c50`
7. `dm_king_probe_finalize()` computes overall PASS/FAIL
8. Stage B is appended with fsync (post-call result)
9. Complete diagnostic is written to `Documents/king-probe.txt`
10. Boot gate is cleared only if probe passed AND `Documents/king-probe-continue` marker exists
11. If cleared, `dm_ios_launch_guest()` starts `dm_main()` on a detached thread

A separate boot gate in `Host/ios/Sources/main.m` (`front_ios_boot()` → `dm_ios_launch_guest()`) checks `king_diagnostic_should_block()` before starting guest execution. A separate `dm_ios_launch_guest()` entry point allows Swift to start the guest after the gate is cleared.

The probe result is exposed via `KingProbeView` in `LibraryView.swift`, showing `Documents/king-probe.txt` contents.

### BuildPipeline packaging changes
`packageStage` now writes `switchforge-game.json` into the IPA when `carriesGameCode` is true, computing section hashes from the linked executable and module/gate data from the v3 index. The manifest is added to `placements` so it ships inside the bundle, and `bundleResources` excludes any template copy to avoid duplicate archive entries. A manifest failure now fails the package stage rather than producing an IPA that cannot be played. `AppModel.load()` reports invalid manifest errors and restores the manifest's game record when it is not already in the library.

The unsafe `MachO.asExecutable()` dylib-to-executable header conversion and `rejectedTemplate` recovery path have been removed from `BuildPipeline`. A transformed installed executable is no longer accepted as a template. Only a clean same-build host executable may be used. (Template preservation via post-build script is tracked separately.)

### Next evidence and gates
1. Re-run the IPA workflow after the current fixes are reviewed: the test target no longer depends on the app, the test scheme no longer builds the device host for the simulator, and the app target retains the ARM64 runtime sources and `-mcpu=apple-m1` needed for the iPhoneOS build. The Alpine host cannot execute Swift/XCTest locally.
2. Run the new production-loader fixture and the Swift tests in native arm64 Darwin CI; record exact workflow/run results. A pass proves only the synthetic loader path, not the game.
3. Obtain the existing `rewrite-nxnative` output from this King run—at minimum `subsdk0.fixups.tsv`, `.gates.tsv` and `.patched.bin`, plus the same three files for `main`, `rtld`, `subsdk1` and `sdk`. Do not rerun extraction or expose keys. Compare each actual geometry against the producer and C-reader requirements; fix only an evidenced producer defect.
4. Establish a valid Apple-backed resign/install path and game-data placement in the installed host’s container. Then test indexed mapping and guest entry, followed by the real King launch on iPhone. Do not label geometry repair, fixture pass, or IPA structure as playability.
