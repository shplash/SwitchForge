# DMMODIDX v3 revised design

Status: **design revision only**. No application, converter, parser, mapper, loader or runtime source was changed. Nothing was committed or pushed. The original [design](DMMODIDX-v3-design.md) and the [independent review](DMMODIDX-v3-independent-review.md) are unmodified.

The rejected proposal tried to build a second mapper. This revision starts from the opposite rule:

> DMMODIDX supplies metadata and signed-section byte ranges to the existing vendored loader. It does not reimplement mapping, gates, symbol resolution or relocation.

## 1. Revised architecture and data flow

### 1.1 The path that exists today

1. `NSORewriter.rewriteForNxNative` (`NSORewriter.swift:178-215`) produces `<name>.patched.bin`, `<name>.fixups.tsv` and `<name>.gates.tsv` in `Builds/<job>/rewrite-nxnative/` via `NSORewriteArtifacts.stage` (`NSORewriteArtifacts.swift:35-80`).
2. `ConverterPipeline.runForConverter` stages those files and deliberately skips `link` (`ConverterPipeline.swift:31-34`). `HostRuntime.prepare` refuses a nonempty index (`HostRuntime.swift:29-32`).
3. `MachOWriter.write` writes bytes into the link-time `__TEXT,__dmcode` reservation (`ExecutableReservation.c:31-36`, 32 MiB), removes the stale signature and changes no load command (`MachOWriter.swift:531-660`).
4. The vendored loader is reached only through the host: `HostRuntime.prepare` → `dm_ios_main` (`Host/ios/Sources/main.m:267-269`) → `boot_env` → `dm_host_preload_start` (`main.m:188`) → `host_preload` → `load_modules` (`Host/host/main.c:101-151`, `loader.c:854-885`).
5. Inside `load_modules`, three calls consume external inputs:
   - `read_layout(m, dir)` — reads `*.fixups.tsv` (`loader.c:249-303`);
   - `map_image(m, dir)` — on iOS calls `getsectiondata(IMAGE_MH, "__TEXT", "__dm<name>x0"/..., ...)` (`loader.c:770-803`);
   - `register_gates(m, dir)` — reads `*.gates.tsv` (`loader.c:384-395`).
6. Everything after those calls is loader-internal and already proven: `create_keys`, `tsd_check`, `parse_dynamic`, `install_key_page`, `force_init`, `relocate`, `preload_nros`, `run_module_inits` and guest entry (`loader.c:866-895`, `Host/host/main.c:18-41`).

### 1.2 The revised path

The converter still produces the same three files. A new producer step reads them and writes two signed payloads:

| Payload | Link-time section | Contents |
| --- | --- | --- |
| Index | `__TEXT,__dmcode`, first bytes | header, module records, piece records |
| Module bytes | rest of `__TEXT,__dmcode` | packed text/data/patch/back-patch pieces |
| Gates | `__TEXT,__dmmeta` (new link-time reservation) | gate-table header and gate records |

At runtime:

1. `sf_loaded_module_index` (`App/Sources/Host/EmbeddedModules.c:8-24`) still locates `__dmcode` with `getsectiondata` and parses the version.
2. A new index-source adapter supplies, for each module, the fields `read_layout` would have read and the piece pointers `map_image` would have looked up by section name.
3. `load_modules` calls the index-source variants of `read_layout`, `map_image` and `register_gates` and then runs **unchanged** `parse_dynamic`, key installation, `force_init`, `relocate`, NRO preload and guest entry.
4. `bind_sym`, `resolve_import`, `relr_apply`, `gate_dispatch`, the HLE tables and the forced-takeover table are untouched. No parallel mapper remains in the active path.

`sf_embedded_module_map` / `sf_module_layout_validate` (`App/Sources/Host/EmbeddedModuleMapping.c`, `App/Sources/Backend/Modules/ModuleLayout.c`) are diagnostics from the v1/v2 experiment. They are not part of this path. They stay for the existing fixtures until the fixtures are migrated; they are not extended with gates or symbol relocation.

### 1.3 Required integration hooks

Three minimal hooks in the vendored host are unavoidable if the index is to be the source of truth:

- `read_layout` gains an index-backed variant that fills `module_t` from a v3 record instead of a TSV.
- `map_image`'s iOS branch takes `(section base + offset, length)` from piece records instead of computing a section name.
- `register_gates` gains an index-backed variant that converts gate records to the existing `gate_register(ret_abs, kind, arg, orig)` call.
- `profile_modules` (`Host/host/main.c:73-94`) currently reads `main.fixups.tsv` to choose module names; with v3 it takes the names from the index's module records in load order. No `dm/` sidecars are needed in the IPA.

These are small changes to input acquisition inside `loader.c` / `main.c`. If the team refuses to modify vendored `loader.c`, v3 cannot be implemented: the alternative is reimplementing the loader, which this revision rejects.

## 2. Exact signed-index changes

All integers are little-endian. Every reserved field must be zero. All offsets are byte offsets from the first byte of `__TEXT,__dmcode`; guest offsets are relative to the mapped module base and are signed only where stated.

### 2.1 Header (64 bytes, unchanged size)

| Offset | Width | Type | Field |
| --- | --- | --- | --- |
| 0 | 8 | bytes | `DMMODIDX` |
| 8 | 4 | u32 | version, 1, 2 or 3 |
| 12 | 4 | u32 | header size, 64 |
| 16 | 4 | u32 | `moduleCount`, 1...14 |
| 20 | 4 | u32 | `pieceCount`, <= 48 |
| 24 | 4 | u32 | `indexBytes` = `64 + moduleCount*144 + pieceCount*40`, must be <= 4096 |
| 28 | 4 | u32 | flags, zero |
| 32 | 8 | u64 | reserved |
| 40 | 8 | u64 | reserved |
| 48 | 8 | u64 | reserved |
| 56 | 8 | u64 | reserved |

There is no `metaOffset`, no `metaLength` and no CRC in the index. Gate metadata lives in its own section (section 3); the executable's code signature is the integrity mechanism. `MachOWriter.write` removes the stale signature and the sideloader signs the final bundle (`MachOWriter.swift:588-590, 610-646`).

### 2.2 Module record (144 bytes)

| Offset | Width | Type | Field and loader use |
| --- | --- | --- | --- |
| 0 | 16 | bytes | name, 1...10 ASCII `[A-Za-z0-9_-]`, zero padded → `m.name` and `profile_modules` |
| 16 | 16 | bytes | build ID, raw first 16 bytes → `m.build_id` (hex-formatted at load) |
| 32 | 4 | u32 | `firstPiece` |
| 36 | 4 | u32 | `pieceCount` for this module, 3 or 4 |
| 40 | 4 | u32 | `firstGate` |
| 44 | 4 | u32 | `gateCount` |
| 48 | 4 | u32 | flags, zero |
| 52 | 4 | u32 | reserved |
| 56 | 8 | i64 | `patchDelta` → `m.patch_off` (signed; never `u64`) |
| 64 | 8 | u64 | `imageSize` → `m.image_size` (`IMAGE_SIZE`) |
| 72 | 8 | u64 | `fileImageLen` → `m.file_image_len` (`FILE_IMAGE_LEN`) |
| 80 | 8 | u64 | `backOff` → `m.back_off` |
| 88 | 8 | u64 | `backLen` → `m.back_len` |
| 96 | 8 | u64 | `keyPageOff` → `m.key_page_off` |
| 104 | 8 | u64 | `textEnd` → `m.text_end` |
| 112 | 8 | u64 | `roOffset` → `m.ro_off` |
| 120 | 8 | u64 | `dataOffset` → `m.data_off` |
| 128 | 16 | u32[4] | `keyIndices` → `m.key_idx[KEY_N]` |

`KEY_PAGE_SIZE` is always `0x4000` (`loader.c:296`) and is set by the adapter, not stored. `m.size` and `m.patch_len` are derived by the existing `map_image` from piece lengths and the sign of `patchDelta` (R3, R9, N8).

### 2.3 Piece record (40 bytes, packed, positional)

| Offset | Width | Type | Field |
| --- | --- | --- | --- |
| 0 | 4 | u32 | `kind`: 1 text (`x0`), 2 initialized data (`__img`), 3 patch (`x1`), 4 back patch (`x2`) |
| 4 | 12 | bytes | name for diagnostics only, e.g. `__dmmainx0`; identification is by `kind` and position |
| 16 | 8 | u64 | `offset`, absolute in `__dmcode` |
| 24 | 8 | u64 | `length` |

`firstPiece` and `pieceCount` index a packed global piece table. There are no unused slots (R7, N10). A module normally has three pieces; a fourth exists only when `backLen != 0`. Piece order within a module is fixed: text, data, patch, back patch.

### 2.4 Capacity (R8)

Recomputed from the fields above:

| Modules | Pieces | `indexBytes` | Fits 4096 |
| --- | --- | --- | --- |
| 14 | 42 (3 each) | 64 + 2,016 + 1,680 = **3,760** | yes, 336 bytes spare |
| 13 | 43 (one 4-piece module) | 64 + 1,872 + 1,720 = 3,656 | yes |
| 12 | 48 (4 each) | 64 + 1,728 + 1,920 = 3,712 | yes |
| 14 | 48 | 64 + 2,016 + 1,920 = 4,000 | yes |
| 15 | 45 | 64 + 2,160 + 1,800 = 4,024 | fits arithmetically but exceeds the 14-module policy |

The cap is `moduleCount <= 14` (the converter's names: `rtld`, `main`, `subsdk0...9`, `sdk`, `NSORewriteArtifacts.swift:7`) and `indexBytes <= 4096`, with `pieceCount <= 48`. The 48-piece limit is deliberate policy, not a byte-capacity result: at 14 modules the reservation alone would fit 50 pieces (4,080 bytes), while 51 pieces reach 4,120 bytes. The extra 96 bytes left by the 48-piece choice are reserved headroom. The old v1 reader's 21 is unrelated (N5). The document makes no "exactly 4096" claim.

## 3. Packed executable-section layout and gate storage

### 3.1 Packed pieces

Pieces are stored contiguously in module order, each 16 KiB aligned. A guest-relative `patchDelta` never changes a section offset. This is the loader's own rule: `loader.c:787` requires `z0 + zw == (front ? file_image_len : patch_off)`, and `loader.c:800` maps the patch piece to `base + patch_off` from a different source pointer.

```
__dmcode:
0x0000  index (3760 bytes worst case, then zero padding to 0x1000)
0x1000  alignment gap (12 KiB, zero; pieces need 16 KiB alignment)
0x4000  module 0 text   (x0)
        module 0 data   (__img)
        module 0 patch  (x1)
        module 0 back   (x2, only when present)
        module 1 ...
```

### 3.2 Gate section (R2, R6, K6)

A second link-time reservation is declared in the app target, in the **same `__TEXT` segment**:

```c
__attribute__((used, no_dead_strip, section("__TEXT,__dmmeta"), aligned(16384)))
const unsigned char SwitchForgeMetaReserve[0x44000] = { 0 };
```

It contains a 64-byte header followed by packed gate records. There is no ambiguity about rounded versus exact length: `gateCount` in the header gives the exact byte count; the section size is only the allocation. The writer writes both existing sections in place and removes `LC_CODE_SIGNATURE` once. No load command or executable segment is added; `__TEXT` remains the only executable segment.

Gate section header (64 bytes):

| Offset | Width | Type | Field |
| --- | --- | --- | --- |
| 0 | 8 | bytes | `DMMGTAB0` |
| 8 | 4 | u32 | version, 1 |
| 12 | 4 | u32 | header size, 64 |
| 16 | 4 | u32 | `gateCount`, <= 8192 |
| 20 | 4 | u32 | flags, zero |
| 24 | 40 | bytes | reserved |

Gate record (32 bytes):

| Offset | Width | Type | Field and loader use |
| --- | --- | --- | --- |
| 0 | 8 | i64 | signed `retOffset` → `m.base + ret` in `gate_register` |
| 8 | 8 | u64 | `origOffset` → `g->orig`, the paused thread's PC |
| 16 | 4 | u32 | kind: 1 `svc`, 2 `cntpct`, 3 `cntvct` |
| 20 | 4 | u32 | argument: SVC number <= 0xFFFF, counter register <= 28 |
| 24 | 8 | u64 | reserved |

Worst case: `64 + 8192*32 = 262,208` bytes, rounded to a 0x44000 (278,528-byte) reservation. The 32-byte record size and the 8,192 cap match `hle.c:94-104`. No CRC: the code signature already covers both sections, and adding one would create a third length definition (R14).

## 4. Front-patch and back-patch semantics

The converter's `PATCH_OFF` is the source of truth. `NSORewriter.swift:190-197` chooses a front patch only when the computed trailing patch exceeds `trailingLimit = 0x0700_0000` (112 MiB); otherwise it emits a positive offset. `FILE_IMAGE_LEN` is `roundUp(image.count, 0x4000)`, not a fixed 0xC000 (`NSORewriter.swift:193-194`, N4).

### 4.1 Front patch (negative delta)

Given `patchDelta = -0x1000000`, `fileImageLen = 0xC000`, patch length `0x4000`:

- section bytes are packed: patch at `0x1000`, text at `0x5000`, data at `0x9000` (each page aligned);
- the adapter allocates `|patchDelta| + m->size` and sets `base = allocation + |patchDelta|`, exactly as `loader.c:790-795`;
- the patch piece is remapped to `base + patchDelta` (the allocation start), text to `base`, data to `base + z0`;
- a gate with `retOffset = -0xffffe0` registers at `base - 0xffffe0`, which is 0x20 bytes into the patch; its stub is 40 bytes and returns to `orig + 4` (`NxNativeStubs.swift:127-132`, `Scripts/nso-rewriter-check/loader.c:46-61`).

No 16 MiB hole exists in `__dmcode`; the 16 MiB is address space in the guest mapping only.

### 4.2 Back patch

`loader.c:300-302` requires, when either field is nonzero: negative `patchDelta`, `backOff % 0x4000 == 0`, `backLen % 0x4000 == 0`, `backOff >= keyPageOff + keyPageSize`, and `backOff + backLen == imageSize`. The v3 producer sets a fourth piece only when these hold. `loader.c:801` maps it read-only-execute at `base + backOff`. The producer in this repository does not yet emit a back patch; v3 reserves the representation and the consumer rejects an inconsistent triple (R10).

### 4.3 Constraints checked before mapping

- `patchDelta != 0`, `patchDelta % 0x4000 == 0`, `INT64_MIN` rejected.
- `keyPageOff % 0x4000 == 0`; all four `keyIndices` present and `< 0x1000` (one 16 KiB page of u64 slots).
- Positive delta: `imageSize` need not be stored; `m.size = patchDelta + patchLength` as today.
- Negative delta: `imageSize != 0`, `fileImageLen != 0`, `fileImageLen % 0x4000 == 0`, `keyPageOff + 0x4000 <= imageSize`, `patchLength <= |patchDelta|` (`loader.c:298, 825`).
- `textEnd % 4 == 0`, `roOffset <= dataOffset`, `dataOffset % 0x4000 == 0`.
- A gate's `origOffset` is 4-aligned, `< textEnd`, and the instruction there is a `B` to the stub at `patchDelta + (retOffset - 32)`. The signed fixture asserts exactly this (`Scripts/nso-rewriter-check/loader.c:52-60`), and `hle.c:126,129` passes `orig` to `thr_svc_enter` as a paused thread's PC, so a wrong value corrupt context rather than failing fast (R10/M6).
- Overlap checks compare like coordinate spaces: piece ranges against piece ranges in section space; gate stubs converted to section offsets via `patchPieceOffset + (retOffset - patchDelta)` before any comparison with pieces (R11/M7).

## 5. Loader integration strategy

### 5.1 What changes

Only input acquisition changes:

| Existing call | v3 source |
| --- | --- |
| `profile_modules` TSV read | module names from v3 records in load order |
| `read_layout` fixups TSV | module record fields (section 2.2) |
| `map_image` named-section lookup | piece records: `section base + offset`, `length` |
| `register_gates` gates TSV | gate records: convert kind/arg and call `gate_register` |

### 5.2 What does not change

`create_keys`, `tsd_check`, `parse_dynamic`, `install_key_page`, `force_init`, `relocate`, `relr_apply`, `bind_sym`, `resolve_import`, `force_lookup`, `hle_implements`, `gate_dispatch`, `preload_nros`, `run_module_inits`, `guest_main`, `front_run` and all graphics/HLE code. No new gate semantics, no new relocation semantics, no new module list.

### 5.3 Symbol resolution (K3, R3)

There is no host callback. In `load_modules`, `g_mod` is allocated before `read_layout` (`loader.c:861-864`), and `g_loaded` / `g_nmod` are populated per module after `parse_dynamic` (`loader.c:868-876`). `relocate` runs only after that loop (`loader.c:878`). The index-backed adapter therefore enters the **same** `module_t` objects into the **same** arrays, with `parse_dynamic` building `symtab`, `strtab` and `symh` as today (`loader.c:52-66, 872`). `bind_sym` resolves against a correctly populated `g_loaded` and the existing `swforce`/`swhle` tables. A callback that returned stubs would be wrong and is not part of this design.

The caller chain is unchanged: `HostRuntime.prepare` → `dm_ios_main` → `boot_env` → `dm_host_preload_start` → `dm_main` → `host_preload` → `load_modules`. `HostRuntime.prepare` must stop refusing a nonempty v3 index and instead call the existing boot path with the index source selected; it must still refuse an unrecognised version or a malformed index (section 8).

## 6. Symbol-resolution and relocation handling

The index carries **no** relocation descriptors (K4, R4). The module's own dynamic section already carries `DT_RELA`, `DT_RELASZ`, `DT_JMPREL`, `DT_PLTRELSZ`, `DT_RELR` and `DT_RELRSZ`; `relocs_of` reads them (`loader.c:435-447`). A descriptor would be a duplicate source of truth and would let a signed index redirect the loader away from the module's tables.

The consumer keeps the vendored semantics exactly:

| Relocation | Vendored behaviour | Source |
| --- | --- | --- |
| `R_AARCH64_RELATIVE` | `*where = base + addend` | `loader.c:459` |
| `R_AARCH64_JUMP_SLOT` | `*where = bind_sym(...)`, no addend | `loader.c:461-464` |
| `R_AARCH64_ABS64`, `R_AARCH64_GLOB_DAT` | `*where = bind_sym(...) + addend` | `loader.c:465` |
| `DT_RELR` | even word starts a slot, odd bitmap selects 63 following slots, each `*slot += base` | `loader.c:397-410` |

`relr_apply` has no bounds checks (`loader.c:401-408`). Since game bytes are untrusted, the index path must add a pre-validation pass over `DT_RELR` before calling the unchanged `relr_apply`: every start and every bitmap-selected slot must be 8-byte aligned and lie inside writable data/BSS (`dataOffset <= slot < keyPageOff` or the documented BSS range), and `where += 63` must not exceed that range. This is validation of the *data*, not a new relocation implementation. RE LA/JMPREL targets receive the same bounds check; symbol indices must be `< nsym`. Modules whose dynamic tables cannot be validated are refused before mapping.

## 7. Metadata sizing and validation

| Item | Bytes |
| --- | --- |
| Index header | 64 |
| Module record | 144 (16 name + 16 build ID + 24 u32 + 16 key indices + 9 × 8) |
| Piece record | 40 |
| Worst-case index, 14 modules × 3 pieces | 3,760 of 4,096 |
| Gate header | 64 |
| Gate record | 32 |
| Worst-case gate payload | 262,144 |
| Gate reservation | 278,528 (`0x44000`) |

Balatro's recorded sizes (`ExecutableReservation.c:15-18`) are main 5.4 MB, rtld 65 KB, sdk 14.7 MB ≈ 20.2 MB of real bytes. Rounded pieces, a sub-4 KiB index and at most 256 KiB of gates give roughly 20.5 MiB, comfortably inside the 32 MiB reservation. Balatro's modules are far below the 112 MiB front-patch threshold, so its patches are expected to be trailing; even a front patch would cost only its 16 KiB stub piece in the section, not 16 MiB (the 16 MiB exists only as guest address space).

Validation rules: reject unknown versions; reject nonzero reserved words; check `indexBytes` against the count-derived value and against 4096; check piece offsets, lengths and alignment against the section length; reject overlapping pieces; reject duplicate module names and gate returns; reject a gate table whose `gateCount` exceeds the section capacity; reject a module whose key indices repeat or exceed the page; reject any mismatch between signed geometry and the MOD0 fields in the mapped text. Every failure clears the result and prevents `load_modules` from starting.

## 8. v1/v2 compatibility

`sf_module_index_read` accepts versions 1, 2 and 3 and dispatches on record size (72, 96, 144). Versions 1 and 2 keep their current interpretation: `patchOffset` nonnegative, no gate fields, no key indices in the record. The existing `ModuleEmbeddingTests`, `Scripts/module-index-check` and `Scripts/module-layout-check` continue to run against those paths unchanged.

The v3 producer is the only new writer. Until it is installed, the app writes v1/v2 as today and Play stays blocked. When v3 is present, the loader adapter selects it; a v1/v2 payload in a player build is refused at Play preflight with a named reason, not partially mapped. The reader accepts all three versions so the binary can still run the existing diagnostics.

## 9. Guest-entry and stack requirements

`dm_thread_enter` switches to the SDK-provided guest SP and branches to the guest entry (`entry.S:161-173`). SP alignment at that point is the SDK's responsibility, but the converter emits code that runs after it:

- `NxNativeStubs.spill` emits `stur xN, [sp, #-16/-24/-32]` without adjusting SP (`NxNativeStubs.swift:175-177`), used by `copySlot` (`:137-142`) and the TLS/TLR paths (`:89-102`). AAPCS64 has no red zone; a signal or gate frame delivered in that window can overwrite the spilled register.
- The gate stub itself is safe: `stp x29,x30,[sp,#-16]!` and `ldp` adjust SP (`NxNativeStubs.swift:128-130`).

This is in scope and unresolved (R13/M9). Before v3 can be called ready, the rewriter must either adjust SP around every below-SP spill or store those registers in the thread's TLS block. The design does not assume the host fixes it. x18 remains a TSD slot: `thread.c:15` clears physical x18 and `hle.c:119-120` writes counter results into `g_key18`; any guest x18 use not handled by the existing rewriter patterns remains an outstanding site and must keep the module refused.

## 10. Test fixtures proving the proposal

No test below has been run; these are the fixtures that must be added before implementation is accepted.

1. **Packed layout round trip.** Build a v3 index from the synthetic package, write index and pieces into `__dmcode`, re-parse from the written Mach-O and compare every field and byte offset. Assert no gap between pieces.
2. **Front patch through the real loader.** Feed the existing fixture values (`patch -0x1000000`, `fileImageLen 0xC000`, three gate rows) through the index adapter into `load_modules` on arm64 Darwin; assert `m.base - 0x1000000` is the patch, gate returns are `base + ret`, and `getsectiondata` is never called for a module piece. Remove the loose-sidecar step from the signed fixture's active path.
3. **288 MiB BSS.** `keyPageOff 0x1200c000`, `imageSize 0x12010000` = **302,055,424** bytes (288.06 MiB; `NSORewriterTests.swift:122`), total front span `0x13010000` = 319,291,392. Assert only a few KiB are stored in the section and BSS pages are zero and non-executable (M3/M4).
4. **Balatro capacity.** Use the recorded 5.4 + 0.065 + 14.7 MB sizes, assert `indexBytes <= 4096`, all pieces page aligned, and total payload `< 32 MiB`; assert a deliberately oversized module is refused by name.
5. **Gates.** 128 gates to force the separate section; duplicate return, wrong kind, out-of-range argument and an `origOffset` whose instruction is not a branch to the stub all refused; 8,192 accepted, 8,193 refused.
6. **Relocations.** Relative RELA and a bounded `DT_RELR` accepted through the existing `relocate`; out-of-range RELR slot, bad symbol index, JUMP_SLOT with a bad symbol and an unknown relocation type refused before mapping.
7. **Back patch.** Construct the `loader.c:300-302` triple and assert a fourth piece is mapped RX at `base + backOff`; reject each violated constraint.
8. **Compatibility.** v1 and v2 fixtures pass their current checks; the v3 reader returns a named "unsupported version" for version 4.
9. **Stack.** Disassemble generated stubs and assert every below-SP store is preceded by an SP adjustment and that SP remains 16-byte aligned at gate entry.

## 11. Explicit resolution of K1-K5 and R1-R14

| Finding | Resolution |
| --- | --- |
| K1 | Section 3.1: pieces packed, no 16 MiB hole; `patchDelta` guest-relative only; front reservation is guest address space (`loader.c:790-795`); Balatro fits. |
| K2 | Section 3.2: gate data in its own link-time section; `gateCount` gives exact length; no `metaLength`; CRC removed, signature is integrity. |
| K3 | Section 5.3: no callback; the index adapter fills the same `g_mod`/`g_loaded` and runs `parse_dynamic` before `relocate`. |
| K4 | Section 6: no relocation descriptors; existing `DT_*` tables and `relocs_of` remain the source of truth. |
| K5 | Section 1/5: index replaces TSV and named-section lookup inside `load_modules`; no parallel mapper in the active path. |
| K6 / R6 | Section 3.2: separate link-time section in the same `__TEXT` segment, created like `__dmcode`; no new load command, no new segment. |
| R1 | Packed pieces; front example redrawn in 4.1. |
| R2 | One length definition; header + records in a dedicated section. |
| R3 | Loader state populated by `load_modules`; callback deleted. |
| R4 | Relocation descriptor table deleted. |
| R5 | Re-based on `loader.c` inputs. |
| R7 | Packed, positional piece records; no unused slots. |
| R8 | Correct capacity table: 3,760 at 14×3, no "exactly 4096" claim. |
| R9 | Correct decimal 302,055,424; `imageSize` is guest image extent; `m.size` derived as in `map_image`. |
| R10 | `patchLength <= |patchDelta|`, back-patch triple, gate `origOffset` instruction check. |
| R11 | Gate returns converted to section offsets before overlap tests. |
| R12 | Reader accepts versions 1, 2 and 3. |
| R13 | Below-SP spills declared in scope and unresolved; must be fixed before Play (section 9). |
| R14 | CRC removed; `hle.c` citation corrected to 94-104; relocation cap removed with descriptors; piece cap set by `indexBytes`. |

Minor issues: N1 fixed above; N2 fixed by removing the table; N3 moot; N4 corrected in 4; N5 stated in 2.4; N6 fixed by `pieceCount`/`backLen`; N7 moot with a dedicated section; N8 fixed by storing `keyIndices` in the index; N9 fixed by storing all TSV-derived fields; N10 fixed by kind/position instead of name.

## 12. Remaining blockers

1. **Vendored loader modification is required.** Three input-acquisition hooks in `loader.c` and one in `main.c`; without them v3 cannot replace named-section lookup.
2. **Producer work.** `EmbedPlanner` must parse signed `PATCH_OFF` and the remaining TSV fields, emit v3 records and gate rows, and place every piece in packed order.
3. **Stack spills.** `NxNativeStubs.spill` writes below SP without adjusting it; guest entry is not safe until fixed.
4. **Physical-device gate.** `getsectiondata("__TEXT","__dmcode")` has never been exercised on an iPhone; all signed-layout evidence is CI-only.
5. **Malformed-module coverage.** `relr_apply` needs pre-validation; symbol-bearing modules need real `bind_sym` state, which only the unchanged `load_modules` supplies.
6. **Shader path.** Balatro's LÖVE/GLSL path and BKTR update merging are outside this design.

## 13. Self-review and verdict

| Challenge | Answer |
| --- | --- |
| Packed executable bytes preserved? | Yes: section offsets come from piece records; guest delta applies only to the mapping. |
| Balatro fits 32 MiB? | Yes on recorded sizes (~20.5 MiB including worst-case gates), assuming real patch sizes match the device measurements; not a device verification. |
| Reuses the vendored loader? | Yes: `load_modules`, `parse_dynamic`, `relocate`, gates and HLE all remain the active implementation. |
| Avoids duplicate relocation/symbol logic? | Yes: no descriptors, no callback, no second module list. |
| Producer and consumer agree on every field? | Only on paper until the writer and reader are implemented; the field list is derived from the fields `read_layout` actually reads. |
| v1/v2 compatibility? | Reader accepts all three; writer changes only when v3 is enabled. |
| Can the app reach the loader? | The call chain exists; it currently refuses a nonempty index and must be changed as specified. |

**Verdict: still blocked, but the architecture is now correct.** The remaining blockers are concrete implementation tasks and one real code defect (below-SP spills), not a parallel loader. The format is ready to be implemented in two reviewed steps: (1) index writer/reader plus the `read_layout` and `map_image` input hooks, with no gates; (2) gate records plus the `register_gates` hook and RELR pre-validation. Play stays disabled until both steps pass the fixtures in section 10 and a device proves the section lookup.

No build, unit test, Darwin harness, workflow or device run was performed for this revision; no such result is claimed.
