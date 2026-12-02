# Embedded module loading

## Status
Work is on `runtime/embedded-modules`, pushed to `origin` and checked by CI. Goal: first frame of Balatro (fallback: The King is Watching) on iPhone 15 Pro. Guest code must be embedded before signing in the single executable segment; conversion, game data, and keys stay on the phone. The app's converter now produces a v3 index and gate table, writes both into the template's reserved sections, and Play accepts a v3 executable. **Nothing indexed has been installed or run on a device yet.**

## Implementation checkpoint
- The index codec (`ModuleIndexV3.h/.c`, `ModuleIndexV3Write.h/.c`) and the gate codec (`ModuleGateTable.h/.c`) are in source and checked in CI: 64 codec checks, plus the module-source fixture.
- The loader's index source (`Host/host/module_source.h/.c`) and its hooks in `Host/host/loader.c` fill `module_t`, map the packed pieces and register the gates through the vendored `gate_register`. `Host/host/main.c` takes the module list from the index. `relocate` now validates RELA/JMPREL targets, symbol indices and every `DT_RELR` slot against the writable image before writing anything, for index-loaded modules only.
- **The producer is in source.** `EmbedPlanner` parses the NxNative fixups (`PATCH_OFF`, `KEY_PAGE_OFF`, `RO_OFF`, `DATA_OFF`, the four `KEY_*_IDX` slots) and the module's `.gates.tsv`, and `embed` returns a v3 payload plus a `DMMGTAB0` table when every module carries those fields; a legacy rewrite keeps the v1/v2 payload. `BuildPipeline.linkStage` reads `rewrite-nxnative/` when the converter staged it (else the legacy `rewrite/`), writes `__dmcode` and then `__dmmeta` through `MachOWriter.write`, and `ConverterPipeline` no longer skips the link stage. `ExecutableReservation.c` reserves `__TEXT,__dmmeta` (0x44000).
- `HostRuntime.prepare` uses `sf_loaded_module_index_summary`: no index boots as before, v3 is validated (index and gate table) and boots, v1/v2 is refused with its version in the message.
- **A segment-space gap is now legal in v3.** A module's bss does not travel in the section: the data piece ends at the initialized image and the patch piece follows it in the section, with `patchDelta` still the guest offset. The reader requires `file_image_len == text+data`, `patchDelta >= file_image_len`, and no overlap; the loader maps the patch at the guest offset. Without this a real module (Balatro: 277 MB of bss) could not be embedded at all. This corrects the revised design's contiguity rule and is recorded here rather than edited into the design document.
- Minis's review of the producer found that the packed body was appended without the page padding its recorded offsets assume, so a second module's bytes would have landed before its index said. Fixed: the body is padded to each module's rounded offset. The zero-gate preflight now also reports a malformed `__dmmeta` instead of ignoring it, so `HostRuntime.prepare` and `dm_module_source_open` agree on that case.
- Validation tightened after the Minis audit: thread-slot indices are bounded by the key page (`< 0x800`), counter gate destinations by the rewriter's range (`<= 28`), and the reader now requires `file_image_len <= image_size` and `key_page_off + 0x4000 <= image_size`.
- Verification: `Scripts/check-module-index.sh` runs the codec, the module-source fixture, and a new producer→adapter fixture — `Scripts/producer-check` writes real `__dmcode`/`__dmmeta` bytes from `EmbedPlanner` and the C harness opens them through `dm_module_source_open`. `App/Tests/EmbedPlannerV3Tests.swift` checks the produced records byte for byte.
- Not done: a device run, and the front-patch producer (a negative `PATCH_OFF` is still refused by name). The below-SP spill fix is in this checkpoint.

## Converter checkpoint
- `NSORewriteArtifacts.stage` publishes `.patched.bin`, `.fixups.tsv` and `.gates.tsv` per module in one rename, and refuses a partial set. The link stage now consumes them.
- Stubs cover SVC, CNTPCT/CNTVCT, TLS/TLR, including the virtual x18 slot. The producer checks branch and ADRP reach and refuses unsupported register forms. It is not a full code or dynamic-table validator.
- The legacy `rewrite/` path is unchanged and is still what a build without the converter uses.

## Verification
- [Check embedded module layout](https://github.com/shplash/SwitchForge/actions/workflows/module-index.yml) runs the v1/v2 index check, the v3 codec, the module-source fixture, the producer fixture and the layout checks on a portable clang, then compiles the module sources for `iphoneos` and maps a signed arm64 module.
- [Check NSO rewrite ABI](https://github.com/shplash/SwitchForge/actions/workflows/nso-rewriter.yml) links the v3 codec and the index source into the signed arm64 fixture, so they compile where the real loader runs. Its own modules still come from named sections: the index path is compiled there, not exercised.
- The build workflow compiles the app (including the new Swift producer and the `__dmmeta` reservation) and runs the unit tests, which include `EmbedPlannerV3Tests`.
- No device has run an indexed build. No guest instruction has executed from an indexed section.

## Independent audit findings (Minis, `minis-research.md`)
- **SF-APP-001 (preflight rejects v3):** resolved — `HostRuntime.prepare` dispatches on the version and accepts a validated v3 index.
- **SF-IDX-002 (slot index past the key page):** resolved — the reader, writer and producer all bound the index by `0x800`; boundary tests accept `0x7ff` and reject `0x800`.
- **SF-GATE-003 (counter destination x29/x30):** resolved — the gate codec and the producer reject any counter argument above 28.
- **SF-MAP-004 (guest geometry not bounded):** partly resolved — `file_image_len <= image_size` and the key page inside `image_size` are now reader rules; the loader's own `install_key_page` bounds check remains the last line.
- **Open:** no production-path fixture maps the index's pieces through `load_modules` on Darwin; the arm64 fixture still uses named sections. A malformed index is rejected before mapping by the reader and adapter, but the exact `load_modules` call chain is only compiled, not run, in CI.

## The below-SP spills (R13/M9), fixed
`NxNativeStubs.spill` used to emit `stur xN, [sp, #-16/-24/-32]` without adjusting SP in `copySlot` (3 stores) and the TLS/TLR `msr` path (2 stores). AAPCS64 has no red zone, so an asynchronous signal delivered inside that ~4-8 instruction window could overwrite the spilled guest register — silent corruption, not a mapping or boot blocker. Every spilling stub now starts with `sub sp, sp, #32`, stores at `[sp, #0/#8/#16]` and ends with `add sp, sp, #32`; the two pc-relative constants in `copySlot` were moved with the instructions, and the gate stub's geometry and every recorded return offset are unchanged. `NSORewriterTests` asserts SP discipline for all three stubs, and the loader's stub fixture is untouched.

## Next checkpoint
1. Add the production-path fixture: generated v3 index over the synthetic modules, mapped through the real `read_index_layout`/`map_index_image`/`register_index_gates` on arm64 Darwin.
2. Device run: install an indexed build, prove `getsectiondata("__TEXT","__dmcode")`, mapping, gate registration, and a first frame on Balatro.
3. Later: RELR coverage on a real module, guest-entry register state, and Balatro's RomFS/GLSL path. BKTR merging is still unsupported.
