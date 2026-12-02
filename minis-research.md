# SwitchForge — Minis independent engineering audit

**Live document:** findings for FreeMilk; updated 2026-12-02 03:42 UTC. Minis edits this file only.

## 1. Current executive findings

The active branch is `runtime/embedded-modules`. FreeMilk pushed the first loader integration for DMMODIDX v3; code now has an index/gate parser and an iOS loader path, but the app-level Play preflight still uses the v1/v2 parser. Thus a v3 executable is currently rejected before the newly added loader is reached. The converter still has no v3 producer, and no indexed Play/device execution is established.

**Immediate:** resolve SF-APP-001 before claiming that `fc946bd` completes v3 runtime integration. Tighten malformed key-slot and gate-register bounds before mapping/dispatch; see SF-IDX-002 and SF-GATE-003. Run the new portable adapter test, but do not confuse that with iOS remapping, a signed IPA, or device execution.

## 2. Current repository and commit state

- Checkout: `/var/minis/mounts/SwitchForge` (mounted and accessible, including `.git` and the existing research file).
- Branch/HEAD at 03:42 UTC: `runtime/embedded-modules`, `422dc360e2840355d0abe117d34f8ad802f4d7a0` (`Build the fixture index in its packed section`); it matched `origin/runtime/embedded-modules` and GitHub at the last check.
- Recent commits from reviewed baseline `8d2751a76a3eb3d4175e5796a34ad83c157b1ad7`: `fc946bd` (“Load modules from the signed v3 index”), `4d55a94` (“Drop the unused fixture parameter”), and `422dc36` (make the fixture use the shared packed code/index section).
- At the last worktree check, remaining uncommitted changes were mode-only changes removing executable permission from `Host/ios/tools/build_ipa.sh` and `Host/ios/tools/compile_check.py`. No source edits were left uncommitted then. Confirm before relying on this snapshot; FreeMilk is active and the mount is live.
- The pre-existing `minis-research.md` was only `### Minis Research`; this expanded document replaces that stub. Other repository files are outside Minis’ edit authority.

## 3. Immediate findings for FreeMilk

### SF-APP-001 — App preflight rejects v3 before runtime loader startup

- **Severity:** High (blocks the indexed Play path) · **Confidence:** High · **Status:** Confirmed integration gap; unresolved.
- **Relevant commit/state:** `fc946bd6c0a62daa4435457715449f2ecd2235fb`, carried into `422dc360e2840355d0abe117d34f8ad802f4d7a0`.
- **Affected code:** `App/Sources/Host/HostRuntime.swift`, `prepare()`; `App/Sources/Host/EmbeddedModules.c`, `sf_loaded_module_index()`; `App/Sources/Backend/Modules/ModuleIndex.c`, `sf_module_index_read()`.
- **Problem and consequence:** the app’s Play preflight still calls the v1/v2 reader, which explicitly accepts only versions 1 and 2. `prepare()` returns that error before calling `dm_ios_main()`. The new v3 loader entry in `Host/host/loader.c` is therefore not reached for a v3-bearing executable.
- **Recommended direction:** make the preflight dispatch to the v3 validator for v3 (and retain deliberate v1/v2 behavior), share a single validated source/count contract with the host, and test no-index, each supported legacy version, valid v3, malformed v3, and that refusal occurs before runtime startup.
- **Verification required:** application-level tests/build and then a signed, installed iPhone run through the exact v3 path. Source inspection establishes the rejection; no App/device execution was performed in this audit.

### SF-IDX-002 — v3 accepts thread-slot indices outside the 16 KiB key page

- **Severity:** Medium (memory-safety invariant for malformed v3 input) · **Confidence:** High · **Status:** Confirmed validation defect; unresolved.
- **Relevant commit/state:** v3 parser from `9582358e79a0`, hardened in `8d2751a76a3e`, now consumed by the loader added in `fc946bd` and present at `422dc36`.
- **Affected code:** `App/Sources/Backend/Modules/ModuleIndexV3.c`, `sf_module_index_v3_read()` (key-index check); `Host/host/loader.c`, `install_key_page()`; `Host/host/module_source.c`, `dm_module_source_open()`.
- **Problem and consequence:** the parser permits indices `< 0x1000`; a `0x4000`-byte page of `uint64_t` entries holds only `0x800`. Index `0x800` is already one element past the page. The loader writes `page[key_idx]` after accepting the parsed source. The writer self-validates using this same parser. This is a malformed-index path, not evidence that the current converter emits such indices.
- **Recommended direction:** validate against the key-page byte size `0x4000 / sizeof(uint64_t)` (exclusive upper bound `0x800`) consistently in reader/writer and add boundary tests: accept `0x7ff`; reject `0x800`, `0xfff` in both serialized-reader and writer tests.
- **Verification required:** run malformed-index tests with ASan/UBSan and prove rejection before mapping or key-page writes. No malformed runtime execution is claimed.

### SF-GATE-003 — Gate table permits counter destinations the rewriter deliberately rejects

- **Severity:** Medium (guest register/frame integrity) · **Confidence:** High · **Status:** Confirmed contract mismatch; unresolved.
- **Relevant commit/state:** `fc946bd6c0a62daa4435457715449f2ecd2235fb`, present at `422dc360e2840355d0abe117d34f8ad802f4d7a0`.
- **Affected code:** `App/Sources/Backend/Modules/ModuleGateTable.c`, `check_record()`; `App/Sources/Backend/Package/NxNativeStubs.swift`, counter rewrite guard (`r < 29`); `Host/host/hle.c`, `gate_dispatch()`; `Host/host/entry.S`, gate-frame save/restore.
- **Problem and consequence:** a counter record with argument 29 or 30 passes the gate parser (`argument > 30` is the current rejection), but the producer refuses to rewrite those destinations. The gate trampoline restores guest general registers only through x28; x29/x30 carry trampoline/frame control state. `gate_dispatch()` writes `regs[g->arg]` for non-x18 destinations. Thus an invalid table can cause a counter value to overwrite trampoline state rather than a supported guest result.
- **Recommended direction:** align the parser’s counter-register range to the producer/dispatcher contract (currently 0–28; x18 has its special TLS-slot handling) and add tests rejecting 29/30/31, including the reader path.
- **Verification required:** test the actual gate path with supported boundary destinations and register sentinels; no invalid-gate execution was run.

### SF-MAP-004 — v3 geometry validation does not fully bound mapped guest extents

- **Severity:** Medium (potential unsafe mapping for malformed metadata) · **Confidence:** High · **Status:** Confirmed validation gap; unresolved.
- **Relevant commit/state:** v3 parser `8d2751a76a3e`, consumed by the new mapper in `fc946bd`, still present at `422dc36`.
- **Affected code:** `App/Sources/Backend/Modules/ModuleIndexV3.c`, `sf_module_index_v3_read()` front/trailing geometry; `Host/host/module_source.c`, `dm_module_source_open()`; `Host/host/loader.c`, `map_index_image()` and `install_key_page()`.
- **Problem and consequence:** the parser bounds piece ranges in the packed section, but does not require the front-patch initialized image (`file_image_len`) to fit within `image_size`, nor consistently establish that all mapped data/key-page extents fit the mapper’s `m->size`. The mapper reserves `pre + m->size` and then remaps pieces at offsets derived from the metadata. `install_key_page()` checks the key page only after piece remapping. A malformed signed index can therefore reach mapping with guest-space geometry the reader did not prove safe. The existing `NSORewriter.Geometry` normally derives saner values; that does not replace validation at this binary boundary.
- **Recommended direction:** validate overflow-safe inequalities before any mapping: `file_image_len <= image_size` for front layout, data/file ranges, key-page end, back-patch range, and every mapped `[offset,length)` against the allocated guest span. Make failed validation occur before `vm_allocate`/`vm_remap` and before global loader state changes.
- **Verification required:** serialized malformed cases for front-file-over-image, key page beyond map, boundary equality, and arithmetic extremes; exercise the exact mapper preflight with a mocked mapping API or a safe platform-specific fixture. No iOS VM mapping was executed here.

## 4. Ongoing commit reviews

- **Initial reviewed baseline:** `8d2751a76a3eb3d4175e5796a34ad83c157b1ad7`, branch `runtime/embedded-modules`.
- **`fc946bd` — signed v3 index loader:** added gate-table codec, module source adapter, loader mapping/gate registration, module selection, and test/build wiring. Review found SF-APP-001, SF-IDX-002, SF-GATE-003, and SF-MAP-004. The implementation is a new source path, not evidence of a completed conversion-to-IPA path.
- **`4d55a94` — unused fixture parameter:** two fixture parameter/reference changes; no runtime behavior change apparent from the diff.
- **`422dc36` — packed fixture section:** the test now passes the same packed buffer as index and code, matching loader’s section contract. This improves realism; it does not exercise `getsectiondata`, iOS `vm_remap`, or `HostRuntime.prepare`.
- **Current uncommitted work:** last checked, only executable-mode changes to two iOS helper scripts remained. If direct `./build_ipa.sh` or `./compile_check.py` invocation is intended, loss of mode `100755` breaks it; confirm whether intentional and preserve the existing invocation convention.
- Continue comparing each new remote/local commit and updating findings by hash. FreeMilk’s uncommitted tree is visible through the mount; review it read-only.

## 5. DMMODIDX v3

- Current format: 64-byte header, 144-byte module records, 40-byte packed piece records; declared limits 14 modules/48 pieces; fixed little-endian encoding and v3 reader/writer.
- The standalone v3 codec fixture at commit `8d2751a` compiled with `clang -std=c11 -Wall -Wextra -Werror` and passed **64 checks** on this host.
- The new module-source fixture at `422dc36` compiled with strict C warnings and passed **48 checks** on this host. These tests validate codecs/adaptation with synthetic arrays; they are not an iOS build, signed binary, or guest runtime test.
- Outstanding: fix key index capacity; align gate register range; broaden geometry checks; include systematic truncation, aggregate gate limits, corrupt/reserved fields and exact decoded-field comparisons; run sanitizers/fuzzing; integrate the app-level preflight and producer.

## 6. Converter architecture

The converter’s NxNative rewrite currently stages per-module `.patched.bin`, `.fixups.tsv`, and `.gates.tsv` artifacts. `ConverterPipeline.runForConverter` still skips link/embedding. A v3 producer that packs actual rewritten bytes and writes the signed index/gate table has not been verified in this snapshot. Keep conversion success, signed artifact production, and runnable output as distinct outcomes.

## 7. Runtime and embedded modules

The new `Host/host/module_source.c` validates and exposes index records; `Host/host/loader.c` now has a separate index-backed metadata/mapping/gate path. It reuses existing loader relocation/initialization after mapping, but the app preflight blocks v3 before this path as currently written. Legacy TSV loading remains as a fallback. Tests should verify that a nonempty malformed v3 source cannot silently fall back to stale sidecars.

## 8. Loader integration

The exact integration test currently tests `dm_module_source_open()` and record extraction, not the production `load_modules()` call chain. Required next test: signed v3 section → app preflight → module discovery → `read_index_layout` → production `map_index_image` → production gate registration → relocations, with a refusal path before mapping for every invalid table. Test zero-gate and front/back/trailing cases.

## 9. NxNative

The pinned upstream reference recorded in the repository is `a2b819fd787a7370776edce5936e6a9577961150`. The current Swift rewriter is a subset; `outstandingSites == 0` on synthetic data does not prove general NSO support. Keep upstream’s actual source and project-derived behavior separate from independent device evidence.

## 10. iOS and ARM64 compatibility

No iOS simulator/device run, installed signed build, or guest instruction/gate execution was performed in this audit. `vm_remap`/section lookup behavior and the exact entitlement/signing profile still require actual target-device evidence. Initial primary references: [Apple ARM64 platform guidance](https://developer.apple.com/documentation/xcode/writing-arm64-code-for-apple-platforms), [Arm AAPCS64](https://github.com/ARM-software/abi-aa/blob/main/aapcs64/aapcs64.rst), [Arm AAELF64](https://github.com/ARM-software/abi-aa/blob/main/aaelf64/aaelf64.rst). Findings about guest stack/red-zone behavior must use Apple’s platform contract, not generic AAPCS alone.

## 11. Performance and memory

No benchmark of the new packed loader, real module set, map-time resident memory, virtual address reservation, or cold/warm iPhone start was performed. Measure index parse and per-module mapping separately, peak resident memory during conversion and runtime, and behavior under iOS memory pressure before expanding game support.

## 12. Testing and verification

**Actually run in this audit:**
- `ModuleIndexV3.c` + writer + fixture at the immutable 8d2751a snapshot: `DMMODIDX v3 codec: 64 checks passed`.
- Current mounted `ModuleIndexV3.c`, writer, `ModuleGateTable.c`, `module_source.c` + `Scripts/module-source-check/main.c`: `embedded module source: 48 checks passed`.
- Current mounted adapter/index/gate C translation units: `clang -std=c11 -Wall -Wextra -Werror -fsyntax-only` succeeded.

All output binaries were directed to `/tmp`; no build artefacts were written into the active repository. These checks do not validate iOS-only code paths, run the app, map actual image sections, sign/install an IPA, execute guest code, or establish game boot.

Minimum reliable gate before enabling Play: production-path signed-section fixture; malformed geometry/gate/key tests with sanitizers; host-specific/iOS-target compile; actual signed install and on-device section lookup/map; tiny guest code through TLS/counter/SVC gates with full GPR/SIMD/SP/flags and multithread checks; a real target game’s RomFS/shader/input/audio/save validation.

## 13. External technical research

Initial authoritative starting points are Arm AAPCS64/AAELF64 and Apple ARM64 platform guidance (above). Nintendo NSO/Horizon details remain reverse-engineered/community evidence unless an official source is identified. The broader external source review is still in progress; distinguish upstream implementation claims from reproduced SwitchForge behavior.

## 14. Alternative approaches and recommendations

Prefer one v3 source-of-truth adapter into the existing loader over a second mapper or resolver. Keep v1/v2 support only if intentionally required. Do not enable Play based on codec success alone. Before broadening games, prove the intended first game through the full converter → signed executable → loader → device runtime path and explicitly enumerate unsupported NSO/NRO, relocations, syscalls, graphics/shaders, updates, DLC, memory, and lifecycle cases.

## 15. Outstanding questions

1. When will the on-device converter generate packed v3 code/index/gate sections, including the mandatory app-level preflight update?
2. Does the generated `__dmmeta` reservation always contain a valid gate header when total gate count is zero?
3. Which malformed dynamic-table/relocation checks are guaranteed before the existing loader’s `parse_dynamic()` runs?
4. Will CI compile the iOS-specific mapper and exercise exact production `load_modules()` behavior, not only a host-independent adapter?
5. Are the two uncommitted executable-bit changes to helper scripts intentional?
6. What exact signed/install configuration and target iPhone will be used for the first indexed guest-execution proof?

## 16. Resolved findings and historical notes

- **Resolved by `422dc36`:** module-source fixture now places the index and packed pieces in the same code buffer, as the runtime loader expects.
- **Resolved in `8d2751a`:** v3 capacity is explicitly capped at 48 pieces, record struct sizes are asserted, writer count/capacity checks are covered, and the section’s 4 KiB reservation is tested.
- Earlier DMMODIDX v3 design/review/handover documents are historical design evidence; treat current source and commit state as authoritative.