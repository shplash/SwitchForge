# SwitchForge — Minis independent engineering audit

**Live document:** findings for FreeMilk; updated 2026-12-02 04:20 UTC. Minis edits this file only.

## 1. Current executive findings

The active branch is `runtime/embedded-modules`. FreeMilk has added an uncommitted Swift v3 producer, gate-section reservation and v3 app preflight on top of the pushed loader. Independent source review and a matching C-reader probe found that the producer currently writes piece bytes at locations that do not match its index offsets, and its representative 0x2000 data-piece fixture encodes a 0x6000 file image and 0xA000 patch-piece offset that the v3 reader rejects. This makes the current producer the immediate blocker; no Swift build or current-WIP CI result is available yet. The loader and app still lack an on-device proof.

**Immediate:** resolve SF-APP-001 before claiming that `fc946bd` completes v3 runtime integration. Tighten malformed key-slot and gate-register bounds before mapping/dispatch; see SF-IDX-002 and SF-GATE-003. Run the new portable adapter test, but do not confuse that with iOS remapping, a signed IPA, or device execution.

## 2. Current repository and commit state

- Checkout: `/var/minis/mounts/SwitchForge` (mounted and accessible, including `.git` and the existing research file).
- Branch/HEAD at 04:19 UTC: `runtime/embedded-modules`, local `cb86e4218089c000d49be26fefad2c05032dd43a` (`Add the Minis audit findings`); pushed `origin/runtime/embedded-modules` is `cdbcbe19c6efbf34e6b8dfedb0e581e53dda9e11`. The local branch is one commit ahead; `cb86e42` only commits the research document.
- Since baseline `8d2751a...`, pushed implementation commits are `fc946bd` (loader source), `4d55a94` (fixture cleanup), `422dc36` (packed-section fixture), and `cdbcbe1` (handover update). The latest producer, app preflight, mapping and test changes are **uncommitted** and visible in the mount.
- Current uncommitted files at 04:19 UTC include `EmbedPlanner.swift`, `BuildPipeline.swift`, `ConverterPipeline.swift`, the v3 reader/loader/preflight, gate reservation, new `EmbedPlannerV3Tests.swift`, and `Scripts/producer-check`. Confirm status again before relying on this snapshot; FreeMilk is actively changing it.
- The pre-existing `minis-research.md` was only `### Minis Research`; this expanded document replaces that stub. Minis edits only this file; it has not been staged, committed or pushed by Minis.

## 3. Immediate findings for FreeMilk

### SF-APP-001 — App preflight rejects v3 before runtime loader startup

- **Severity:** High (blocks indexed Play until the current WIP is verified) · **Confidence:** High · **Status:** Fix attempted in uncommitted WIP; not yet tested or pushed.
- **Relevant state:** originally introduced by `fc946bd`; current candidate fix is uncommitted atop `cb86e4218089c000d49be26fefad2c05032dd43a`.
- **Affected code:** `App/Sources/Host/HostRuntime.swift`, `prepare()`; `App/Sources/Host/EmbeddedModules.c`, new `sf_loaded_module_index_summary()`; v1/v2 `ModuleIndex.c` and v3 `ModuleIndexV3.c`.
- **Original issue:** the app’s Play preflight called the v1/v2 reader, which explicitly accepts only versions 1 and 2, so it returned before `dm_ios_main()` and never reached the v3 loader.
- **Attempted fix:** the current uncommitted diff dispatches a v3 index to the v3 reader, checks the separate gate table, and permits version 3 in `HostRuntime.prepare()`. This appears to address the original version mismatch at source level.
- **Residual concern:** in the zero-gate case, `sf_loaded_module_index_summary()` ignores `sf_gate_table_read()` errors when a gate section exists but is malformed; `dm_module_source_open()` later treats that same section as an error. Keep the preflight and runtime validation consistent and test absent, valid-empty and malformed gate sections.
- **Verification required:** C/Swift build, both v3 preflight and loader tests, malformed/no-gate cases, and then a signed installed-device run. No current-WIP App build or device test has been performed.

### SF-IDX-002 — v3 accepts thread-slot indices outside the 16 KiB key page

- **Severity:** Medium · **Confidence:** High · **Status:** Reader/writer and producer checks fixed in current uncommitted WIP; awaiting commit/CI.
- **Relevant state:** original defect at baseline `8d2751a...`; fix currently uncommitted atop `cb86e4218089c000d49be26fefad2c05032dd43a`.
- **Affected code:** `ModuleIndexV3.c` `sf_module_index_v3_read()`; `Host/host/loader.c` `install_key_page()`; `EmbedPlanner.swift` `sourceLayout()`.
- **Problem:** the baseline parser accepted indices `<0x1000`; a `0x4000`-byte key page contains `0x800` u64 entries, so 0x800 is one-past. The writer self-validates through this parser.
- **Attempted fix:** current WIP rejects indices `>=0x800` in the v3 reader and producer; tests cover 0x7ff accepted and 0x800/0xfff rejected.
- **Verification:** rebuilt the current reader/writer fixture in the mounted tree: `DMMODIDX v3 codec: 69 checks passed`. This is portable C test evidence, not iOS mapping/device execution. Require the next relevant CI run before marking fully resolved.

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