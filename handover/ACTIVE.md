# Embedded module loading

## Status
Work is on `runtime/embedded-modules`, pushed to `origin`. The app is now built and tested on this branch: `build.yml` runs on it, so `xcodebuild test` compiles `HostRuntime.swift`, `BuildPipeline.swift`, `ConverterPipeline.swift` and `EmbedPlannerV3Tests.swift`, and the same job builds the `iphoneos` app and packages an ad-hoc-signed IPA as a workflow artifact. Publishing to the draft release stays gated to `main`. **Nothing indexed has been installed or run on a device yet.**

## Implementation checkpoint
- The index codec (`ModuleIndexV3.h/.c`, `ModuleIndexV3Write.h/.c`) and the gate codec (`ModuleGateTable.h/.c`) are in source and checked in CI: 69 codec checks.
- The loader's index source (`Host/host/module_source.h/.c`) and its hooks in `Host/host/loader.c` fill `module_t`, map the packed pieces and register the gates through the vendored `gate_register`. `Host/host/main.c` takes the module list from the index. `relocate` validates RELA/JMPREL targets, symbol indices and every `DT_RELR` slot against the writable image before writing anything, for index-loaded modules only.
- **The producer is in source and its output is consumed.** `EmbedPlanner` parses the NxNative fixups and `.gates.tsv`, and `embed` returns a v3 payload plus a `DMMGTAB0` table when every module carries those fields; a legacy rewrite keeps the v1/v2 payload. `BuildPipeline.linkStage` reads `rewrite-nxnative/` when the converter staged it, takes its module order from `NSORewriteArtifacts.moduleNames` (so `subsdk*` modules are no longer dropped), and writes `__dmcode` then `__dmmeta` through `MachOWriter.write`. `ConverterPipeline` no longer skips the link stage. `ExecutableReservation.c` reserves both `__TEXT,__dmcode` and `__TEXT,__dmmeta`.
- `HostRuntime.prepare` uses `sf_loaded_module_index_summary`: no index boots as before, v3 is validated (index and gate table) and boots, v1/v2 is refused with its version in the message.
- **A segment-space gap is now legal in v3.** A module's bss does not travel in the section: the data piece ends at the initialized image and the patch piece follows it in the section, with `patchDelta` still the guest offset. The reader requires `file_image_len == text+data`, `patchDelta >= file_image_len`, and no overlap; the loader maps the patch at the guest offset and bounds the key page against the mapped size before reserving anything. Without this a real module (Balatro: 277 MB of bss) could not be embedded at all.
- Validation tightened after the Minis audit: thread-slot indices are bounded by the key page (`< 0x800`), counter gate destinations by the rewriter's range (`<= 28`), the reader requires `file_image_len <= image_size` and the key page inside `image_size`, an absent `.gates.tsv` is now refused for a module the fixups mark as v3 (an empty one states zero gates), and a nonblank gate row with fewer than four fields is an error.
- Verification: `Scripts/check-module-index.sh` runs the codec, the module-source fixture and the producer→adapter fixture (`13 checks`); `App/Tests/EmbedPlannerV3Tests.swift` checks the produced records byte for byte and is now compiled and run by `build.yml`.
- Not done: an install, a device run, and the production-path fixture that maps the index's pieces through `load_modules` on Darwin. The blob-shift measurement (`-Wl,-sectcreate` of the produced bytes into a loader harness) is designed but not built.

## Converter checkpoint
- `NSORewriteArtifacts.stage` publishes `.patched.bin`, `.fixups.tsv` and `.gates.tsv` per module in one rename, and refuses a partial set. The link stage consumes them.
- Stubs cover SVC, CNTPCT/CNTVCT, TLS/TLR, including the virtual x18 slot; every stub that spills adjusts SP (no red zone in AAPCS64). The producer checks branch and ADRP reach and refuses unsupported register forms.

## Verification
- [Check embedded module layout](https://github.com/shplash/SwitchForge/actions/workflows/module-index.yml): source checks, the v1/v2 index check, the v3 codec, the module-source fixture, the producer fixture, layout checks, the `iphoneos` compile of the module sources and a signed arm64 module mapping.
- [Check NSO rewrite ABI](https://github.com/shplash/SwitchForge/actions/workflows/nso-rewriter.yml): the Swift rewriter tests (including SP discipline and stub slot checks) and the signed arm64 loader fixture.
- [Build SwitchForge IPA](https://github.com/shplash/SwitchForge/actions/workflows/build.yml): the app build, the unit tests, the signed `iphoneos` app and the packaged IPA.
- No device has run an indexed build. No guest instruction has executed from an indexed section.

## Independent audit findings (Minis, `minis-research.md`)
- **SF-APP-001:** resolved — `HostRuntime.prepare` dispatches on the version and accepts a validated v3 index.
- **SF-IDX-002:** resolved — reader, writer and producer bound the index by `0x800`; boundary tests accept `0x7ff` and reject `0x800`.
- **SF-GATE-003:** resolved — the codec and the producer reject a counter argument above 28.
- **SF-MAP-004:** resolved — the reader bounds `file_image_len` and the key page against `image_size`, and the mapper bounds the key page against the mapped size before `vm_allocate`/`vm_remap`.
- **SF-PROD-005/006:** resolved — the packed body is padded to each module's page-rounded offset, the data piece is a whole mapping page, and the thread slots are read as decimal; the generated index opens through the real C adapter (`producer bytes: 13 checks passed`).
- **SF-PROD-007:** resolved — the link stage no longer hard-codes `main`, `rtld`, `sdk`; the indexed path uses the converter's module list, `subsdk*` included.
- **SF-PROD-008:** resolved — an absent gate sidecar is refused and a nonblank short row is an error.
- **SF-BUILD-010:** resolved — `build.yml` now runs on this branch, so the four Swift files are compiled and their tests run.

## Next checkpoint
1. The production-path fixture for the index: run the rewriter on the synthetic modules, pass its bytes through `EmbedPlanner`, link the result as `__TEXT,__dmcode`/`__dmmeta` into the existing signed loader harness, and call `dm_index_open` → `read_index_layout` → `map_index_image` → `register_index_gates` → `relocate` against it.
2. Install the IPA artifact from the build run on the iPhone and prove `getsectiondata("__TEXT","__dmcode")`, the mapping, the gate registration and a first frame on Balatro.
3. Later: RELR coverage on a real module, guest-entry register state, and Balatro's RomFS/GLSL path. BKTR merging is still unsupported.
