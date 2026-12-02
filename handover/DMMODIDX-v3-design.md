# DMMODIDX v3 proposal

Status: **design only**. Nothing in this document is implemented. No application, converter, parser, mapper or runtime source was changed.

This proposal resolves the seven incompatibilities recorded in [ACTIVE.md](ACTIVE.md). It is derived from the source in this repository and the vendored NxNative loader, not from an assumed reference implementation.

## 1. Why v1 and v2 cannot be extended in place

| Constraint | v1 / v2 reality | Consequence |
| --- | --- | --- |
| `PATCH_OFF` | `EmbedPlanner.number` parses it as `UInt64` (`EmbedPlanner.swift:105-114`); v1/v2 records store `u64 patchOffset` | A negative front patch from `rewriteForNxNative` (`NSORewriter.swift:190-197`) cannot be represented |
| Gate records | No gate table; `ModuleLayout.c:126` refuses `gate_count != 0` | Signed gate stubs cannot be registered through the index |
| Metadata region | `MANIFEST_REGION = 0x1000` and `encodedSize <= MANIFEST_REGION` | 8,192 gates would need 256 KiB at 32 bytes each; a constant change alone does not define placement, bounds or overlap rules |
| Fixture path | `Scripts/nso-rewriter-check/loader.c` materialises loose `.fixups.tsv` / `.gates.tsv` sidecars into `getsectiondata` named sections | It never exercises the app's `sf_module_index_read` / `sf_module_layout_validate` / `sf_embedded_module_map` path |
| Relocations | `ModuleLayout.c:41-89` accepts only `R_AARCH64_RELATIVE` and a null symbol table | `ABS64`, `GLOB_DAT`, `JUMP_SLOT` and `DT_RELR`, all handled by `loader.c:397-470`, are unrepresented |
| Guest entry | x18, stack alignment and general register state are properties of the vendored host's threads and gates, not of any index record | The index can only describe bytes and geometry; it cannot certify guest-entry correctness |

v3 is therefore a new format with a new version number and a separate extended-metadata region. Existing v1 and v2 readers stay as they are.

## 2. Region layout inside `__TEXT,__dmcode`

The reservation is 32 MiB (`App/Sources/Backend/MachO/ExecutableReservation.c`). All offsets in the index are absolute byte offsets from the section's first byte; all guest offsets are relative to the mapped module base.

```
0x0000 ┌──────────────────────────────────────────────┐
       │ Region A: fixed index, bytes [0, 0x1000)     │
       │ header + module records + piece records      │
       │ never holds variable-length tables           │
0x1000 ├──────────────────────────────────────────────┤
       │ Per-module code/data/patch pieces            │
       │ page aligned, non-overlapping                │
       │ a front patch may be followed by zeros that  │
       │ are not written but are part of the image    │
       ├──────────────────────────────────────────────┤
       │ Region B: extended metadata (page aligned)   │
       │ relocation descriptors, then gate records    │
       │ offset and length come from the header       │
       └──────────────────────────────────────────────┘
```

Region B is one contiguous, page-aligned byte range. It must not overlap Region A or any piece. The producer may place it after the last piece; the consumer validates every range before reading any table. The zero gaps left by front patches and by the trimmed tail need not be written: `__dmcode` is a zero-filled reservation.

### Gate-table storage decision

Three options were considered.

1. **Extend the 4096-byte manifest.** Rejected. The fixed region is limited by the module and piece tables themselves (see the worst-case calculation below); a variable-length gate array inside it has no room and would force a module cap below the 14 names the converter already recognises.
2. **Separate signed Mach-O metadata section.** Rejected. `MachOWriter.write` deliberately adds no load commands; a new section cannot be declared after linking without breaking the single-segment design.
3. **One dedicated metadata region inside `__dmcode`, addressed by `(offset, length)` from the header.** **Recommended.** It stays inside the existing signed segment, needs no load command, has explicit bounds, and can be validated before any gate is trusted.

The recommendation does not simply raise a constant: the header carries the region's offset and length, the producer places it after all pieces, and the consumer checks alignment, bounds, non-overlap with every piece, and exact table sizes derived from the counts.

## 3. Binary layout

All integers are little-endian. All reserved words must be zero. Structures are packed with natural alignment; every record size is a multiple of eight.

### 3.1 Header (64 bytes)

| Offset | Width | Type | Field and meaning |
| --- | --- | --- | --- |
| 0 | 8 | bytes | Magic `DMMODIDX` |
| 8 | 4 | u32 | Version, exactly `3` |
| 12 | 4 | u32 | Header size, exactly `64` |
| 16 | 4 | u32 | `moduleCount`, 1...14 |
| 20 | 4 | u32 | `pieceCount`, <= 42, sum of all `pieceCount` fields |
| 24 | 4 | u32 | `gateCount`, <= 8192, sum of all module gate counts |
| 28 | 4 | u32 | `relocCount`, <= 126, count of relocation descriptors |
| 32 | 8 | u64 | `indexBytes` = `64 + moduleCount*168 + pieceCount*40`; must be <= 4096 |
| 40 | 8 | u64 | `metaOffset`, 16 KiB aligned, 0 when both `gateCount` and `relocCount` are 0 |
| 48 | 8 | u64 | `metaLength` = `relocCount*32 + gateCount*32`, rounded up to 16 KiB by the producer but validated against the exact sum |
| 56 | 4 | u32 | CRC-32 of bytes `[0, indexBytes)` with this field zero; detects torn writes only, not tampering |
| 60 | 4 | u32 | Flags, zero |

### 3.2 Module record (168 bytes, one per module in load order)

| Offset | Width | Type | Field and meaning |
| --- | --- | --- | --- |
| 0 | 16 | bytes | Name, 1...10 ASCII `[A-Za-z0-9_-]`, zero padded |
| 16 | 16 | bytes | Build ID, first 16 raw bytes of the NSO build ID, at least one nonzero |
| 32 | 4 | u32 | `firstPiece`, index into the global piece table |
| 36 | 4 | u32 | `pieceCount`, 2...4 |
| 40 | 4 | u32 | `firstGate`, index into Region B's gate table |
| 44 | 4 | u32 | `gateCount` |
| 48 | 4 | u32 | `firstReloc`, index into Region B's relocation table |
| 52 | 4 | u32 | `relocCount` |
| 56 | 4 | u32 | Flags, zero |
| 60 | 4 | u32 | Reserved, zero |
| 64 | 8 | u64 | `imageBase`, absolute position of guest base in `__dmcode`; 16 KiB aligned |
| 72 | 8 | u64 | `imageSize`, sum of this module's piece lengths |
| 80 | 8 | u64 | `textEnd`, guest-relative, exclusive, multiple of four |
| 88 | 8 | u64 | `roOffset`, guest-relative start of read-only data |
| 96 | 8 | u64 | `dataOffset`, guest-relative start of writable initialized data, 16 KiB aligned |
| 104 | 8 | u64 | `initializedEnd`, guest-relative end of initialized bytes |
| 112 | 8 | u64 | `bssEnd`, guest-relative end of zero-fill |
| 120 | 8 | u64 | `keyPageOffset`, guest-relative 16 KiB thread-slot page |
| 128 | 8 | u64 | `vmSize`, guest span mapped by the host |
| 136 | 8 | i64 | `patchDelta`, signed guest-relative position of the primary patch |
| 144 | 8 | i64 | `patchDelta2`, signed guest-relative position of a second patch, 0 when absent |
| 152 | 8 | u64 | `initializedSize`, stored data bytes after rounded text |
| 160 | 8 | u64 | `bssSize`, zero-filled bytes before the key page |

`patchDelta` is the value the converter already writes into `PATCH_OFF`: positive for a trailing patch, negative for a front patch. It is never stored as `u64`.

### 3.3 Piece record (40 bytes)

| Offset | Width | Type | Field and meaning |
| --- | --- | --- | --- |
| 0 | 16 | bytes | Name: `__dm<name>x0` (text), `__img` (initialized data), `__dm<name>x1` / `x2` (patches). Unused slots are all zero |
| 16 | 8 | u64 | `offset`, absolute in `__dmcode`, 16 KiB aligned for executable pieces |
| 24 | 8 | u64 | `length`, multiple of four |
| 32 | 4 | u32 | Flags: bit 0 executable, bit 1 patch. `__img` has flags 0 |
| 36 | 4 | u32 | Reserved, zero |

A module uses 2...4 records. The concrete ordering is fixed: text, initialized data, primary patch, optional second patch. The consumer reconstructs the guest image from these records and the deltas; it never assumes adjacency beyond what the record offsets state.

### 3.4 Relocation descriptor (32 bytes, in Region B, before gates)

| Offset | Width | Type | Field and meaning |
| --- | --- | --- | --- |
| 0 | 4 | u32 | `moduleIndex`, must be in range and agree with the module's `firstReloc` range |
| 4 | 1 | u8 | `kind`: 1 RELA, 2 JMPREL, 3 RELR |
| 5 | 1 | u8 | Reserved, zero |
| 6 | 2 | u16 | Flags, zero |
| 8 | 8 | u64 | `guestOffset`, start of the existing dynamic table in guest memory |
| 16 | 8 | u64 | `byteLength` |
| 24 | 8 | u64 | `entryCount` |

Entry sizes are fixed: RELA and JMPREL are 24 bytes, RELR is 8. `byteLength == entryCount * entrySize` is mandatory. The descriptor points at tables that already live in the module's initialized data; it does not copy them.

### 3.5 Gate record (32 bytes, in Region B, after relocation descriptors)

| Offset | Width | Type | Field and meaning |
| --- | --- | --- | --- |
| 0 | 8 | i64 | `retOffset`, signed guest-relative return point from `gate_register` |
| 8 | 8 | u64 | `origOffset`, guest-relative original instruction, `< textEnd` |
| 16 | 4 | u32 | `kind`: 1 `svc`, 2 `cntpct`, 3 `cntvct`. `obs` and `spin` are reserved and rejected |
| 20 | 4 | u32 | `arg`: SVC number <= 0xFFFF; counter destination register <= 28 |
| 24 | 8 | u64 | Reserved, zero |

The converter's gate TSV already carries exactly these five values in the same meaning (`NxNativeStubs.swift:41-50`), with signed return offsets for front patches.

### 3.6 Worst-case sizes

| Table | Calculation | Bytes |
| --- | --- | --- |
| Header | fixed | 64 |
| Modules | 14 * 168 | 2,352 |
| Pieces | 42 * 40 | 1,680 |
| **Region A total** | 64 + 2,352 + 1,680 | **4,096 exactly** |
| Relocation descriptors | 126 * 32 | 4,032 |
| Gates | 8,192 * 32 | 262,144 |
| **Region B payload** | exact sum | 266,176 (~260 KiB) |
| Region B written, page aligned | round up 266,176 to 16 KiB | 278,528 |

The module names the converter recognises are `rtld`, `main`, `subsdk0`...`subsdk9`, `sdk` (`NSORewriteArtifacts.swift:7`): 14 names, so the 14-module cap is not arbitrary. Region A reaches exactly 4096 only when every module takes four pieces; that layout has zero slack for another field, so any future v3 field requires a new version. Region B is far inside the 32 MiB reservation: even with 14 front patches of 16 KiB each (229,376 bytes) and Balatro's roughly 20 MB of real module bytes, under 1 MB of metadata is added. The writer must still check the whole payload against the section capacity and fail rather than truncate.

## 4. Gate-table storage and executable geometry

### 4.1 Front patch

`rewriteForNxNative` chooses a front patch when the trailing patch would exceed its limit. It emits `PATCH_OFF = -0x1000000`, writes the image bytes to a file of `FILE_IMAGE_LEN = 0xC000` bytes, and appends the stub bytes. The TSV gate returns are also signed (`-0xffffe0`, `-0xffffb8`, `-0xffff90` in the unit test).

For v3 the producer places the patch piece first in the section, then leaves the front reservation as unreferenced zero bytes, then places the module image at `imageBase = patchPieceOffset + |patchDelta|`. The consumer computes:

- guest base = allocated base + `|patchDelta|` when `patchDelta < 0`;
- patch guest address = guest base + `patchDelta`;
- gate return address = guest base + `retOffset` (a signed value, so a front-patch gate returns into the patch below the base).

This is the same computation the vendored loader uses: `read_layout` parses the signed offset (`loader.c:257`), `map_image` allocates `pre + size` and adds `pre` to the base (`loader.c:786-795`), `register_gates` adds the signed return offset to `m->base` (`loader.c:391`), and `module_of` treats the front area as part of the module (`loader.c:113-118`).

### 4.2 Writable memory

Only the `__img` piece is copied into writable guest pages. Text and patch pieces are shared read-only-execute pages from `__TEXT`; BSS is anonymous zero memory; the key page is written by the host, then made read-only. This matches the existing mapper (`EmbeddedModuleMapping.c:35-51`) and the vendored loader (`loader.c:796-802`, `install_key_page` at 374-382). v3 changes no memory permission: the patched executable bytes remain in `__TEXT,__dmcode`, and writable game data remains non-executable.

### 4.3 Multiple patches

`patchDelta` describes `x1`; `patchDelta2` describes an optional `x2` back patch. A patch with `length == 0` and delta 0 is absent. The producer in this repository does not yet emit `x2`; v3 reserves the representation and the consumer must validate that a nonzero second patch has a nonzero length and does not overlap text, data, BSS or the key page.

## 5. Relocation model

### 5.1 What the vendored loader actually does

From `Host/host/loader.c`:

- `relr_apply` (397-410) walks DT_RELR: an even 8-byte word starts a new slot; an odd word is a 63-bit bitmap of following slots; each selected slot gets `+= base`. **The vendored implementation does no bounds check.** A malformed RELR can write anywhere.
- `relocate` (450-470) reads DT_RELA and DT_JMPREL. `R_AARCH64_RELATIVE` writes `base + addend`. Other types call `bind_sym`: forced takeover first, then defined symbols resolved in load order (an earlier module's definition wins), undefined weak symbols with no definition and no HLE implementation bind to zero. `JUMP_SLOT` writes the resolved address; `ABS64` and `GLOB_DAT` write resolved address plus addend.
- `bind_sym` depends on `resolve_import` and the host's `swhle` / `swforce` tables (`hle.c:30-79`, `hle.c:213-238`). Those are host functions and tables, not data an index can carry.

### 5.2 What the indexed adapter does today

`ModuleLayout.c:41-89` reads the dynamic table itself, requires a single null symbol and a one-byte string table, accepts only relative RELA, and bounds-checks targets against data/BSS or the patch. It has no RELR path and no symbol binding. It therefore supports a strict subset.

### 5.3 v3 representation

The index stores **descriptors**, not copied relocation entries. For each module it may describe up to three tables: RELA, JMPREL and RELR. Each descriptor gives guest offset, byte length and entry count; the consumer validates the descriptor and then walks the table in place with the vendored semantics.

| Type | v3 kind | Supported by vendored loader | Indexed adapter status after v3 |
| --- | --- | --- | --- |
| `R_AARCH64_RELATIVE` | part of RELA kind 1 | yes | supported; target must be in writable data/BSS |
| `R_AARCH64_ABS64` | RELA kind 1 | yes, via `bind_sym` + addend | **describable, not implemented** until a host bind callback exists |
| `R_AARCH64_GLOB_DAT` | RELA kind 1 | yes, via `bind_sym` + addend | **describable, not implemented** |
| `R_AARCH64_JUMP_SLOT` | JMPREL kind 2 | yes, via `bind_sym`, no addend | **describable, not implemented** |
| `DT_RELR` | RELR kind 3 | yes, `*slot += base` | **describable, not implemented**; must add the bounds check the vendored loader lacks |

Representing a relocation is not the same as supporting it. v3 deliberately separates the two. The first implementation should keep rejecting symbol-bearing modules and should implement RELR only with explicit per-slot bounds checks. Full symbol relocation requires a new host entry point that can call the existing `bind_sym`/`resolve_import` logic; that host change is outside this design and is listed as a blocker.

## 6. Producer / consumer map

| Field | Produced by | Serialised by | Validated by | Consumed by |
| --- | --- | --- | --- | --- |
| Magic, version, header size, counts | `EmbedPlanner.embed` | new v3 encoder in `EmbedPlanner` | `sf_module_index_read` | `sf_module_index_read` |
| `indexBytes`, CRC | v3 encoder | v3 encoder | `sf_module_index_read` | `sf_module_index_read` |
| `metaOffset`, `metaLength` | v3 encoder after layout | header | `sf_module_index_read` | gate and relocation readers |
| Name, build ID | `EmbedPlanner.plan` from file name and `.fixups.tsv` | module record | index reader, `sf_module_layout_validate` against caller metadata | mapper, host build-ID lookup |
| Image base / size, text end | `EmbedPlanner.embed` after paging | module record | index reader | mapper |
| `roOffset`, `dataOffset`, `initializedEnd`, `bssEnd`, `keyPageOffset` | `NSORewriter.Geometry.fixups` → `EmbedPlanner.guestExtent` → MOD0 cross-check | module record | `sf_module_layout_validate` against MOD0 and caller metadata | mapper |
| `vmSize` | `EmbedPlanner` from patch choice and guest extent | module record | index reader | mapper's `vm_allocate` |
| `patchDelta`, `patchDelta2` | signed `PATCH_OFF` from `rewriteForNxNative` | module record | index reader, layout validator | mapper |
| Piece name/offset/length/flags | `EmbedPlanner.plan` + `embed` | piece records | index reader | mapper |
| Gate return, origin, kind, argument | `NxNativeStubs.Gate` → `gates.tsv` | Region B gate record | `sf_module_gate`, layout validator | host `gate_register` through a new adapter call |
| Relocation descriptors | MOD0 dynamic table already embedded in `__img` | Region B descriptor | `sf_module_layout_validate` | future host relocation call |
| Metadata CRC | v3 encoder | trailer of Region B | index reader | rejection on mismatch |

The parser must never infer a field the producer cannot write. Each "new adapter call" above is a required implementation task; no such call exists today.

## 7. Compatibility, rejection and security

- **Versions:** a v3 reader accepts only version 3. Versions 1 and 2 remain readable by the current C reader; a v3-capable reader should return an explicit "unsupported version" error for them rather than partially interpreting them. The Swift diagnostic v1 codec is unchanged.
- **Malformed input:** every public entry point clears its result before validation; a failure leaves `count == 0` and no usable pieces.
- **Signed arithmetic:** reject `INT64_MIN`; compute magnitude as `u64` after checking sign; use `addingReportingOverflow` / checked C equivalents for every sum.
- **Ranges:** every offset and length is checked against the section length; every guest span is checked against `vmSize`; no range may wrap.
- **Overlaps:** sort piece ranges and gate return ranges; reject any overlap. Region B must not overlap Region A or any piece.
- **Duplicates:** reject duplicate module names, duplicate gate return addresses, duplicate piece ranges and repeated first indices.
- **Reserved fields:** any nonzero reserved word is a hard rejection.
- **Integrity:** the executable's code signature covers `__dmcode`; `MachOWriter.write` removes the stale signature and the sideloader signs the final bundle. The CRC-32 detects a torn local write, not an attacker. There is no separate key or secret in the index.
- **Unsupported features:** unknown relocation kinds, symbol-bearing modules, `obs`/`spin` gates, a second patch with unsupported geometry, or any module with outstanding rewrite sites must be refused, never partially mapped.
- **Gate budget:** the sum of all gate counts must be <= 8192, matching `hle.c:95-104` and `NSORewriteArtifacts.swift:8`.

## 8. Concrete examples

### 8.1 Negative front patch with gates

Using the existing synthetic fixture values:

```
PATCH_OFF      = -0x1000000          front patch, 16 MiB reservation
FILE_IMAGE_LEN = 0xC000              initialized image bytes in the file
patch length   = 0x4000              stub bytes, page padded
gates          = (-0xffffe0, svc, 64, 0x8)
                 (-0xffffb8, cntpct, 20, 0xc)
                 (-0xffff90, cntvct, 18, 0x10)
```

Section placement:

```
0x4000        patch piece (__dm<name>x1), 0x4000 bytes
0x4000+...    zero gap, not written
0x1004000     imageBase: text piece (__dm<name>x0), 0x4000 bytes
0x1008000     __img piece, initialized bytes + zero padding
Region B      after the last piece, page aligned
```

Guest mapping:

```
guest base B  = allocation base + 0x1000000
patch address = B - 0x1000000 = allocation base
gate 0 return = B + (-0xffffe0) = allocation base + 0x20
```

This matches the vendored loader: the stub at the gate return is the converter's `stp x29,x30; ...; blr x30; ldp` sequence, and the branch at original site `0x8` targets that stub. The mapper maps the patch and text as signed RX pages, copies only initialized data into RW pages, and leaves BSS zero.

### 8.2 288 MiB BSS fixture

The SDK fixture uses `bss: 0x1200_0000`, a front patch at `-0x1000000`, `IMAGE_SIZE = 0x12010000` (288,177,152 bytes) and `key_page_off = 0x1200c000`. v3 stores `vmSize = 0x12010000`, `bssSize` near 288 MiB, and `initializedSize` of only a few KiB. No BSS bytes are stored in `__dmcode`; the mapper allocates `0x1000000 + 0x12010000` bytes of address space and leaves the BSS pages zero. The gate table and relocation descriptors stay under 300 KiB regardless of the BSS size. This is an address-space calculation, not a claim that a device has been tested.

### 8.3 Gates plus several relocation types

Take a module whose embedded dynamic table at guest `0x4100` contains:

```
DT_RELA   = 0x4200, 2 entries
  { r_offset 0x8000, R_AARCH64_RELATIVE, addend 0x8100 }
  { r_offset 0x8008, R_AARCH64_ABS64, sym 3, addend 0 }
DT_JMPREL = 0x4300, 1 entry
  { r_offset 0x8010, R_AARCH64_JUMP_SLOT, sym 4 }
DT_RELR   = 0x4400, 2 words: { 0x8100, bitmap }
```

v3 emits three relocation descriptors and three gate records as above. The consumer validates that all target slots are inside writable data/BSS, that the RELA/JMPREL/RELR byte lengths match their entry counts, and that no target is in text, the key page or a patch. It then applies `RELATIVE` as `base + addend`. The two symbol-bearing entries are **rejected** by the first implementation until a host bind callback exists; the design can describe them, but do not claim runtime support.

## 9. Required fixtures and regression tests

1. **Writer/parser round trip:** build a v3 index from the signed Mach-O fixture, write it into `__TEXT,__dmcode`, re-parse from the written file and compare every field.
2. **Front patch through the real app path:** the existing synthetic rewriter output must feed a v3 encoder, `sf_module_index_read`, `sf_module_layout_validate` and `sf_embedded_module_map` on arm64 Darwin. Remove the loose sidecar step from that boundary, or keep it only as a separate vendored-ABI test.
3. **Gate table beyond 4096 bytes:** at least 128 gates, proving Region B placement and bounds; reject a gate table whose declared length exceeds the region.
4. **288 MiB BSS:** assert stored bytes, `vmSize`, zero-fill extent and protection boundaries; no 288 MiB write into the section.
5. **Negative and positive patches:** both sign cases, with gate returns inside each patch.
6. **Relocation validation:** relative RELA accepted; RELR out-of-range slot rejected; symbol-bearing RELA and JUMP_SLOT rejected until support exists; wrong entry sizes rejected.
7. **Malformed index matrix:** bad version, truncated header, wrong `indexBytes`, CRC mismatch, nonzero reserved words, duplicate names, overlapping pieces, overlapping Region B, missing metadata when gates exist, overflowed offsets.
8. **Backward compatibility:** v1 and v2 fixtures still pass their current portable and Darwin checks; a v3 reader refuses v1/v2 with a named error.
9. **Capacity:** 14 modules, 42 pieces, 8,192 gates, 126 relocation descriptors; assert Region A is exactly 4096 and that a 15th module is refused.

## 10. Remaining unresolved questions

- **Symbol binding is not available to the adapter.** `bind_sym` and `force_lookup` are host-internal. A host entry point must be designed before `ABS64`, `GLOB_DAT` or `JUMP_SLOT` can be enabled.
- **The Swift producer cannot yet emit negative `PATCH_OFF`.** `EmbedPlanner.number` must learn signed parsing as part of v3 implementation.
- **No Swift producer for gate or relocation tables.** The converter currently writes TSVs; a v3 encoder must consume them.
- **No Swift producer for a back patch (`x2`).** The representation exists; the producer does not.
- **RELR bounds.** The vendored loader has none; the adapter must add them without changing vendored behaviour on valid input.
- **Guest-entry state.** x18 slot handling, stack/frame alignment and host thread startup are properties of `entry.S`, `thread.c` and the loader, not of the index. They remain unverified on a device.
- **Device gate.** `getsectiondata("__TEXT", "__dmcode")` on iOS has never been exercised; all signed-layout evidence is from CI fixtures.
- **Reservation headroom.** A future game larger than the 32 MiB reservation must fail loudly; the writer already has a capacity check, but the v3 encoder must include Region B in it.

## 11. Self-review and recommendation

| Question | Answer |
| --- | --- |
| Can the producer generate every field? | Not today. Signed patch offsets and gate/reloc encoding need new producer code; geometry fields come from existing fixups/MOD0 data. |
| Can v3 represent every required patch and gate? | Yes for both patch signs, two patches per module and the three gate kinds the converter emits. `obs`/`spin` are intentionally excluded. |
| Can the consumer parse the format without ambiguity? | Yes: fixed record sizes, explicit first/count indices, exact byte counts, zero reserved fields and CRC. |
| Can metadata exceed 4096 bytes safely? | Yes, via bounded Region B; worst case ~260 KiB plus page alignment. |
| Are offsets and lengths unambiguous? | Yes: section-absolute for pieces and metadata, guest-relative for geometry and gates, with signed patch deltas. |
| Does the format match the vendored loader? | For mapping, gates and relative relocation, yes; symbol relocation needs a host callback and is explicitly unsupported for now. |
| Does it preserve the executable model? | Yes: one `__TEXT` executable section, no new load command, no JIT, writable data separate and non-executable. |

**Recommendation:** v3 is ready to implement as a binary format, but not ready to enable Indexed Play. Implement it in two reviewed steps: first the encoder/parser/mapper with relative relocations and the existing fixture path moved behind the index; then the host bind callback and symbol/RELR support. Keep Play blocked until the signed fixture runs through the real mapper and a device proves the section lookup.
