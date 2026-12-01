# Embedded module loading

## Status
In progress on `runtime/embedded-modules`, based on PR #7 at `8e779a3abc7cccaaf69f5f4b7b3e3709aa8c591f`. The v2 checkpoint started at `7e7669f3cb563322123afef286ae8dd868ba8ed1`. `main` and PR #7 were not changed. Use `docs/handover.md` for historical device evidence, not current CI or source state.

## Objective and constraints
Get Balatro to its first frame using the vendored host. Keep signed guest code in `__TEXT,__dmcode` in the single executable segment. Game conversion, game data and keys stay on the phone. Use only synthetic CI inputs and do not execute the synthetic guest. The Play preflight still refuses indexed games.

## Loader boundary
- `project.yml` builds `Host/host/loader.c`; the separate `Vendor/NXNNATIVE_REVISION` pin identifies an ignored full checkout. The vendored loader expects named text, writable and patch sections plus fixups and gates. It lacks the later upstream text/data page-separation check and calls startup `DT_INIT` in forward order. The loader and relocator are unchanged by the adapter.
- `DMMODIDX` v2 adds a guest span, initialized non-text size and BSS size to each module record. Stored sizes and offsets are compact and independent. The Swift writer derives extents from a valid MOD0 and preserves v1 output for plans with no extent metadata; mixed v1/v2 plans are refused. The C reader dispatches by wire version and preserves v1 field meanings and bounds. See `docs/module-index.md`.
- `ModuleLayout` requires signed index geometry to match separately supplied runtime metadata before checking MOD0 and dynamic tables. Its current subset is separate RO/data regions, relative-only RELA, no symbols or gates, and a bounded positive patch layout. `EmbeddedModuleMapping` shares signed RX code and patch pages and copies only initialized data into separately protected memory; BSS occupies zero-filled anonymous non-executable pages.

## Verification
- The branch workflow runs `Scripts/check-module-index.sh` on v1 and `Scripts/check-module-layout.sh --portable` on a v2 Mach-O fixture. The fixture stores a 64 KiB module image with a single 16 KiB patch and a guest span over 32 MiB. The portable harness checks unchanged v1 compatibility, v2 sizes, malformed records, overflow and rejected layouts. `--darwin` checks mapping permissions, BSS, two relative relocations and teardown through the existing NxNative functions; `--iphoneos` checks three C objects compile, not the full app. No new job verdict or physical-device run has been established. See https://github.com/shplash/SwitchForge/actions?query=branch%3Aruntime%2Fembedded-modules

## Real-game blockers
- The current NSO rewriter reports SVC and system-register instructions without emitting stubs and gate tables and does not establish complete x18 handling. The adapter refuses symbol relocations, RELR and front/back patch areas. The writer no longer embeds v2 BSS but the rewriter still materializes a dense intermediate file. No production preflight obtains complete trusted layout and gate metadata yet.
- The vendored Balatro profile describes LÖVE assembling GLSL at runtime. iBuilder v0.1.8 `ibuilder-glvk` emits ABI 2 GL tables and per-stage MSL via in-process glslang and SPIRV-Cross; its static scan does not supply runtime GLSL. Patch 0538 is a reference for adapting the vendored host’s shader lookup; no code or dependencies were adopted.
- `RomFSIdentity.publish` links the image in the converter’s container; a separate installed game’s mount is unproven. BKTR merging remains unsupported.

## Immediate next action
Verify the v2 Actions run, especially the real signed Darwin mapping. Then produce and validate the rewriter’s fixup/gate metadata against an independent NxNative fixture before enabling any new guest startup path.
