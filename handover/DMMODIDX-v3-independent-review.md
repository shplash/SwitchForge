# Independent review of the DMMODIDX v3 proposal

Status: **review only**. No application, converter, parser, mapper or runtime source was changed. Nothing was committed or pushed. The reviewed document, [DMMODIDX-v3-design.md](DMMODIDX-v3-design.md), is unmodified.

This review is hostile by design: every size, offset, citation and loader claim in the proposal was recomputed from the source rather than accepted. Where the proposal is right it is recorded as right; where it is wrong the evidence is quoted.

## 1. Verdict

**Not safe to implement as written.** The problem statement in section 1 is accurate and the format arithmetic is mostly correct, but five defects are load-bearing:

1. The front-patch layout in section 4.1 is **not implementable for more than one module**, and its capacity claim is false for the project's own target game. It mirrors a guest-relative delta into the section's byte layout, which the vendored loader does not do and which exhausts the 32 MiB reservation.
2. The header's `metaLength` is defined two incompatible ways, and section 6's Region B CRC contradicts sections 3.1, 3.4 and 3.5.
3. The proposed host symbol-binding callback cannot work: `bind_sym` resolves against the loader's module list, which the indexed mapper never populates.
4. The relocation descriptor table is a second source of truth for data already present in the module's dynamic section, adding a divergence risk and no capability.
5. The design builds a **second loader** that structurally cannot load a real module, while the vendored loader in this repository already implements everything it is being taught.

Point 5 is the strategic one. The index has one necessary job on iOS — tell the loader where embedded bytes are, because a section cannot be declared after linking. The proposal instead grows a parallel mapper (`sf_embedded_module_map` → `sf_module_layout_validate`) that reimplements mapping, relocation and gate handling without symbols, `DT_RELR` or gates. That path is currently unreferenced by any Swift code; `sf_embedded_module_map` has no application caller, only a Darwin harness.

The format itself can be salvaged with the corrections in section 7. The architecture should be re-based first.

## 2. What was checked

| Source | Used for |
| --- | --- |
| `App/Sources/Backend/Modules/ModuleManifest.swift` | v1 codec, field offsets, region rule |
| `App/Sources/Backend/Modules/ModuleIndex.c`, `.h` | v1/v2 reader, capacity, piece chain rules |
| `App/Sources/Backend/Modules/ModuleLayout.c`, `.h` | relative-only relocations, gate rejection, guest layout |
| `App/Sources/Backend/MachO/EmbedPlanner.swift` | producer, `PATCH_OFF` parsing, v2 encoder |
| `App/Sources/Backend/MachO/ExecutableReservation.c` | 32 MiB reservation, real module sizes |
| `App/Sources/Backend/MachO/MachOWriter.swift` | signature stripping, in-place section write |
| `App/Sources/Backend/Package/NSORewriter.swift` | front-patch selection, fixups fields |
| `App/Sources/Backend/Package/NxNativeStubs.swift` | gate TSV contents, stub encoding, SP use |
| `App/Sources/Backend/Package/NSORewriteArtifacts.swift` | 14 module names, 8,192 gate budget |
| `App/Sources/Host/EmbeddedModuleMapping.c`, `EmbeddedModules.c` | the indexed mapper |
| `Host/host/loader.c` | mapping, gates, `DT_RELA`/`DT_JMPREL`/`DT_RELR`, `bind_sym` |
| `Host/host/hle.c` | gate table size, x18 handling, `orig` use |
| `Scripts/nso-rewriter-check/loader.c` | what the signed fixture actually exercises |
| `Scripts/module-layout-check/darwin.c`, `layout.c` | what the indexed path is tested through |

No compiler, unit test or workflow was run for this review. Nothing below is a test result; every claim is a source read or an arithmetic recomputation.

## 3. Confirmed correct

These survive scrutiny and should be kept.

| # | Claim | Evidence |
| --- | --- | --- |
| C1 | v1/v2 cannot represent a negative `PATCH_OFF`: `EmbedPlanner.number` parses `UInt64` | `EmbedPlanner.swift:105-114`, called at `:137`; `ModuleManifest.swift:81` stores `UInt64 patchOffset` |
| C2 | Gate records are absent and refused | `ModuleLayout.c:126` returns "Indexed gate records are not supported by this adapter." |
| C3 | The indexed adapter accepts only relative RELA with a null symbol table | `ModuleLayout.c:41-89`; `ARM64_RELATIVE = 1027` at `:11` |
| C4 | Vendored relocation semantics as stated | `loader.c:459` RELATIVE → `base + addend`; `:464` JUMP_SLOT → resolved address, no addend; `:465` everything else → `v + addend` |
| C5 | `relr_apply` has no bounds check | `loader.c:400-410`; worse than the proposal says — bitmap bits index `where[b]` up to 63 with no range test, and `where += 63` has no table-end test |
| C6 | `bind_sym` order: forced takeover, then load-order definitions, then HLE/stub; weak undefined binds to 0 | `loader.c:414-432` |
| C7 | Gate budget is 8,192 | `hle.c:95` (`GATE_BITS 15`), `:104` (`> (1 << 15) / 4`); matches `NSORewriteArtifacts.swift:8` |
| C8 | 14 module names are all the converter recognises | `NSORewriteArtifacts.swift:7` |
| C9 | Region A worst case is exactly 4,096 bytes | 64 + 14×168 + 42×40 recomputed below |
| C10 | Region B payload 266,176 and page-rounded 278,528 are arithmetically right | recomputed below |
| C11 | `MachOWriter.write` adds no load command and strips `LC_CODE_SIGNATURE` | `MachOWriter.swift:588-590` (keeps up to the signature offset), `:610-646` |
| C12 | Front-patch constants | `NSORewriter.swift:32` `frontReservation = 0x0100_0000`; `:190-197` choice and offset; fixture gate returns −0xffffe0/−0xffffb8/−0xffff90 from `NxNativeStubs.swift:119` (`start + 32`, 40-byte stubs) |
| C13 | The mapper must allocate `|delta| + size` and shift the base | matches `loader.c:790-795` exactly |
| C14 | The signed fixture never exercises the app's index | `Scripts/nso-rewriter-check/loader.c:78-88` materialises TSVs from named sections and calls `read_layout`/`map_image`/`register_gates`/`relocate`, never `sf_module_index_read` |
| C15 | Rejecting symbol-bearing modules is forced, not arbitrary | `loader.c:64` derives `nsym` from `DT_STRTAB − DT_SYMTAB`, so a real symbol table cannot be described by any adapter that does not also implement symbol lookup |

C15 deserves emphasis in the proposal: the null-symbol rule is not a simplification the design chose, it is a consequence of `loader.c:64`. That makes the "describable, not implemented" split in section 5.3 more honest than it reads.

## 4. Critical flaws

### K1. The front-patch section layout is wrong, unimplementable for two modules, and cannot hold the target game

Section 4.1 states:

> the producer places the patch piece first in the section, then leaves the front reservation as unreferenced zero bytes, then places the module image at `imageBase = patchPieceOffset + |patchDelta|`

and section 8.1 draws it: patch piece at `0x4000`, image at `0x1004000`, a 16 MiB hole between them.

**This is not what the vendored loader does, and it is not necessary.** The vendored loader keeps the *stored* bytes packed and applies the delta only to the *mapped* address:

- `loader.c:787` requires `z0 + zw == (front ? m->file_image_len : patch_off)` — the text and data sections are contiguous and their sum is exactly `FILE_IMAGE_LEN`.
- `loader.c:800` then maps the patch section to `base + m->patch_off`, a completely different address from where those bytes sit.
- The macOS branch makes the packing explicit: `loader.c:822-830` reads `raw` as image bytes followed immediately by patch bytes and copies the tail to `m->base + ... , a` — no 16 MiB gap in the file.
- The fixture confirms it: `Scripts/nso-rewriter-check/loader.c:138` runs the front-patch case with `file_image_len == 0xc000` and patch bytes appended after it.

Section offsets and guest addresses are independent by construction: `read_piece` takes an offset, and `sf_embedded_module_map` computes `base + m->patch_offset` for the target while taking the source from `m.patch.offset`. Nothing requires `patch.offset == imageBase + patchDelta`.

**Consequences of the stated rule:**

1. *It cannot describe two modules.* If module 0's image starts at `0x4000` (as section 8.1 shows), no later module can also put its patch piece at `0x4000`. The rule has no collision handling and no offset for the second module's front area.
2. *It exhausts the reservation.* One front patch costs 16 MiB of the 32 MiB section before a single byte of code. The reservation file records the real requirement: "Balatro's are `main` 5.4 MB, `rtld` 65 KB and `sdk` 14.7 MB — about 20 MB together" (`ExecutableReservation.c:15-18`). Adding one 16 MiB gap to that gives ≥ 36 MiB and the writer refuses. The design's target game is refused by the design's own layout.
3. *The headroom claim in section 3.6 is unsupported.* "even with 14 front patches of 16 KiB each (229,376 bytes)" confuses the stub size (16 KiB) with the reservation a front patch requires (`|patchDelta|` = 16 MiB). Fourteen of the latter is 224 MiB.

**Correction (R1):** state that pieces are packed in the section, in module order, page-aligned, and that `patchDelta` is guest-relative only. Delete the `imageBase = patchPieceOffset + |patchDelta|` rule and redraw section 8.1 with `patch` at `0x4000`, `text` at `0x8000`, `img` after it, and the guest mapping still at `base − 0x1000000` for the patch.

### K2. `metaLength` is defined two incompatible ways, and the Region B CRC contradicts the tables

Section 3.1 defines `metaLength = relocCount*32 + gateCount*32`, "rounded up to 16 KiB by the producer but validated against the exact sum". A field cannot both hold the rounded value and validate against the exact sum. The producer and consumer can each be implemented correctly against one reading and disagree on every index.

Section 6 then adds a "Metadata CRC | v3 encoder | trailer of Region B", which makes the region `relocCount*32 + gateCount*32 + 4` bytes — a third length that satisfies neither reading.

**Correction (R2):** store `metaPayloadBytes` (exact table sum, validated as such) and `metaRegionBytes` (the rounded span, validated as `roundUp(metaPayloadBytes, 16384)`), or store only the exact sum and derive the span. If a metadata CRC is kept it needs its own field or must be counted inside `metaPayloadBytes`. One definition, stated once.

### K3. The host bind callback cannot work as described

Sections 5.3 and 10 propose "a new host entry point that can call the existing `bind_sym`/`resolve_import` logic". `bind_sym` is not a free function over a name; it resolves over the loader's own state:

- `loader.c:208-211` `resolve_sym` → `loaded_sym(name)` → `:104-107` iterates `g_loaded`.
- `g_loaded` and `g_mod` are filled only in `load_modules` (`loader.c:861-876`), which the indexed mapper never calls.
- `module_sym` (`:91-103`) needs `m->symtab`, `m->strtab`, `m->symh` and `m->base`, all set by `parse_dynamic` (`:52-66`) on a `module_t` the indexed path never creates.
- `bind_sym` also needs the forced-takeover table (`force_lookup`, `:228-238`) and `hle_implements`.

`sf_embedded_module_map` allocates its own range and returns an `SFEmbeddedModuleMapping`; it registers nothing. A callback built on top of it would find an empty `g_loaded`, resolve every symbol to a stub or zero, and produce a silently wrong image — the exact failure mode the "reject symbol-bearing modules" rule exists to prevent.

**Correction (R3):** the design must state that indexed modules have to be entered into the loader's module list (`g_mod`/`g_loaded`, with `parse_dynamic` run on each) before any symbol relocation is possible. With that stated, the callback becomes unnecessary — see K5.

### K4. Relocation descriptors duplicate the dynamic section

The module's own dynamic table already carries `DT_RELA`, `DT_RELASZ`, `DT_JMPREL`, `DT_PLTRELSZ`, `DT_RELR` and `DT_RELRSZ`. `relocs_of` reads them (`loader.c:435-447`), and the app's adapter already walks the dynamic section itself (`ModuleLayout.c:41-89`). Section 5.3's descriptor gives "guest offset, byte length and entry count" for tables the consumer can locate without it.

That is a second source of truth: a descriptor that disagrees with `DT_RELASZ` either gets ignored (making the field pointless) or trusted (letting a signed index redirect the loader away from the module's real tables). It costs up to 4,032 bytes and buys nothing.

**Correction (R4):** drop relocation descriptors from v3. Validate the dynamic tables in place, as `validate_dynamic` already does, and extend it to `DT_JMPREL` and `DT_RELR`. If a descriptor is kept, it must be validated as *equal* to the dynamic tag it mirrors, and the document must say so.

### K5. The parallel mapper is the wrong boundary and cannot load a real game

The index's necessary function on iOS is to replace named-section lookup, because `MachOWriter.write` can add no section header and `loader.c`'s iOS `map_image` finds its bytes with `getsectiondata("__TEXT", "__dm<name>x0")` (`loader.c:772-778`). Everything else in that function — front and back patches, the `pre + size` allocation, permissions, the key page, gates, `DT_RELR`, symbols — is already implemented and already exercised by the signed fixture.

The proposal instead keeps `sf_embedded_module_map` and `sf_module_layout_validate` and teaches them mapping and relocation. That path:

- cannot bind symbols (K3), so it cannot map any real NSO, which always has a symbol table;
- rejects gates (`ModuleLayout.c:126`), so it cannot run a rewritten module;
- has no `DT_RELR`, which the vendored comment says SDK 20+ modules use and which "Breath of the Wild 1.9.0" needs (`loader.c:397-399`);
- is unreferenced by the app: `sf_embedded_module_map` has no Swift caller; `HostRuntime.prepare` calls only `sf_loaded_module_index`.

**Correction (R5):** re-base the design so the index replaces the *inputs* of `loader.c`, not the loader. Concretely, `read_layout`'s fixups TSV and `register_gates`' gates TSV become reads from the signed index, and `map_image`'s iOS branch takes `(offset, length)` from the index instead of a section name. Then gates, symbols, RELR, key pages and permissions stay in the code that is already proven on device, and the only new risk is the index itself. This is a smaller change than the proposal and is the only route in which a real module can load.

If modifying `Host/host/loader.c` is unacceptable because it is vendored, that decision must be made explicitly and its cost stated, because the alternative is reimplementing the loader.

### K6. Option 2 was rejected on a false premise

Section 2 rejects "separate signed Mach-O metadata section" because "`MachOWriter.write` deliberately adds no load commands; a new section cannot be declared after linking without breaking the single-segment design."

The conclusion is right about *post-link* changes and wrong about the alternative. `__dmcode` itself is not created after linking — it is a link-time reservation declared in `ExecutableReservation.c:31` with `section("__TEXT,__dmcode")` and `aligned(16384)`. A second reservation, `__TEXT,__dmmeta`, is created the same way: a section in the same single executable segment, no new segment, no new load command, `getsectiondata` gives its bounds directly.

That option removes `metaOffset`, `metaLength`, Region A/Region B overlap validation, and the whole of K2, at the cost of one more section and a second `MachOWriter.write` call (which is safe: after the first call the signature is gone and `keptLength` is the whole file).

**Correction (R6):** re-evaluate option 2 with the corrected premise, or justify Region B explicitly on the grounds of not adding a second section. Either answer is defensible; the stated reason is not.

## 5. Major flaws

**M1. Piece-record cardinality is ambiguous.** Section 3.3 says "A module uses 2...4 records" and "Unused slots are all zero", which reads as a fixed four slots per module; section 3.2 carries `firstPiece`/`pieceCount` per module, which reads as a packed variable table. These give different offsets for every piece after the first. The consumer cannot be written from this text. Fix by deleting "unused slots" and keeping `firstPiece`/`pieceCount` with packed records.

**M2. The Region A explanation is arithmetically false.** Section 3.6: "Region A reaches exactly 4096 only when every module takes four pieces". 14 modules × 4 pieces = 56 pieces, above the header's own `pieceCount ≤ 42`, and 64 + 14×168 + 56×40 = 4,656, which fails the 4,096 limit. 4,096 is reached at 14 modules with *three* pieces each. Recomputed capacity:

| Modules | Pieces each | Region A | Fits |
| --- | --- | --- | --- |
| 14 | 3 | 64 + 2,352 + 1,680 = **4,096** | exact |
| 16 | 2 | 64 + 2,688 + 1,280 = 4,032 | yes |
| 12 | 4 | 64 + 2,016 + 1,920 = 4,000 | yes |
| 13 | 4 | 64 + 2,184 + 2,080 = 4,328 | **no** |
| 15 | 2 | 64 + 2,520 + 1,200 = 3,784 | yes |

So the 14-module cap is policy (the converter's names), not capacity, and 16 modules at two pieces also fit. State it that way.

**M3. The section 8.2 decimal is wrong.** `IMAGE_SIZE = 0x12010000` is **302,055,424** bytes (288.06 MiB), not 288,177,152. The value 288,177,152 = `0x112D3C00` is unrelated to any number in the fixture. 288 MiB is 301,989,888 = `0x12000000`, which is the BSS, and the fixture's `key_page_off` of `0x1200c000` makes `image_size = key_page + 0x4000 = 0x12010000`. The total span with the 16 MiB front reservation is `0x13010000` = 319,291,392, which is under `MAX_VM_SPAN` (512 MiB, `ModuleLayout.c:6`) — that part holds.

**M4. `vmSize` is not defined against the v1/v2 meaning.** v2 defines `vm_size = patch_offset + patch_size` (`EmbedPlanner.swift:364-365`, `ModuleLayout.c:111`) and enforces `patch.length == vm_size − patch_offset` (`ModuleIndex.c:57`). With a negative delta that identity is unsatisfiable, and section 8.2's `vmSize = 0x12010000` is the image extent, not the span. State the field's meaning explicitly: bytes from the guest base to the end of the image, with the `|patchDelta|` prefix reserved separately and derived.

**M5. Loader-derived validations are missing.** The proposal validates shape but not the constraints `read_layout` and `map_image` die on:

- `patch.length > |patchDelta|` must be rejected — `loader.c:825`, "patch area of %#llx bytes does not fit in the %#llx before the base".
- A back patch is only legal with a negative delta, and then `back_off % 0x4000`, `back_off ≥ key_page_off + key_page_size`, and `back_off + back_len == image_size` are all mandatory — `loader.c:300-302`. Section 4.3 only requires "does not overlap".

**M6. `origOffset` is under-validated.** It must be four-aligned and must actually hold an instruction of the record's `kind`. `hle.c:126` and `:129` pass `g->orig` to `thr_svc_enter(regs, g->orig)` as the paused thread's PC, so a wrong value corrupts a thread's context rather than failing fast. The signed fixture checks the site (`Scripts/nso-rewriter-check/loader.c:52`, `:55`), so the constraint is known and testable.

**M7. Overlap validation mixes coordinate spaces.** Section 7: "sort piece ranges and gate return ranges; reject any overlap." Pieces are section-absolute; gate returns are guest-relative. They cannot be sorted together. Convert gate returns to section offsets through `imageBase + retOffset` first, and say so.

**M8. The compatibility plan breaks the shipped producer.** Section 7 makes the v3 reader reject versions 1 and 2. The producer in this tree writes v1 (`ModuleManifest.write`) or v2 (`EmbedPlanner.encodeV2`) today, chosen by whether guest extents were found (`EmbedPlanner.swift:266`). A v3-only reader breaks both, including the diagnostic path the existing tests use (`ModuleEmbeddingTests`, `Scripts/module-layout-check/layout.c:17-58`). The reader must accept 1, 2 and 3, dispatching on record size, until the producer no longer emits 1/2.

**M9. The "stack alignment is a host property" claim is wrong for in-repo code.** Section 1 and section 10 defer stack handling to `entry.S`, `thread.c` and the loader. But the converter generates the code that risks it: `NxNativeStubs.spill` emits `stur xN, [sp, #-16]` and `#-24`/`#-32` (`NxNativeStubs.swift:175-177`), used by `copySlot` (`:137-142`) and by the TLS/TLR paths (`:89-102`). Those write below SP without adjusting it, which AAPCS64 does not permit; a signal frame delivered in that window can overwrite the spilled value. The gate stub is fine (`stp x29,x30,[sp,#-16]!` at `:128`, `ldp` at `:130`). This is a real, in-scope hazard that the design classifies as out of scope.

## 6. Minor issues

| # | Issue |
| --- | --- |
| N1 | `hle.c:213-238` is cited for the `swhle`/`swforce` tables. `hle.c` is 133 lines; the gate table is at 95-108 and the HLE lookup at 30-79. The range does not exist. |
| N2 | `relocCount ≤ 126` is unexplained. Three tables × 14 modules = 42. Reducing the cap to 42 changes the payload to 263,488 and leaves the rounded figure at 278,528 unchanged. |
| N3 | The CRC-32 variant is unspecified (polynomial, init, reflection, final xor). Two implementations in two languages will not agree until it is named. |
| N4 | "`FILE_IMAGE_LEN = 0xC000`" is presented as a property of `rewriteForNxNative`; it is `roundUp(image.count, 0x4000)` (`NSORewriter.swift:193-194`) and 0xC000 only for the fixture. |
| N5 | The module cap drops from the v1 reader's 21 (`ModuleIndex.h:7`) to 14 without being noted. |
| N6 | `patchDelta2 == 0` means both "absent" and "a patch at the guest base". Use a flag bit or the piece count. |
| N7 | The last gate record ends with eight zero reserved bytes, so trailing-zero trimming stops inside Region B. It happens to be safe because the section is a zero reservation, but a CRC trailer would remove the question. |
| N8 | `key_indices` stay in `SFModuleLayoutMetadata` (caller-supplied, unsigned) and are the only geometry not cross-checked against the index. |
| N9 | Section 6 says `roOffset`, `dataOffset` and `keyPageOffset` are "produced by `EmbedPlanner`". `EmbedPlanner.parseFixups` reads only `TEXT_END`, `PATCH_OFF` and `BUILD_ID` (`EmbedPlanner.swift:94-114`); `RO_OFF`, `DATA_OFF` and `KEY_PAGE_OFF` are written to the TSV (`NSORewriter.swift:132-155`) and never parsed. The v3 producer must add them. |
| N10 | The v3 data piece is named `__img`, which two modules share. Identification must be positional, not by name. |

## 7. Recomputed capacity

| Quantity | Proposal | Recomputed |
| --- | --- | --- |
| Header | 64 | 64 ✓ |
| Module record | 168 | 64 + 13×8 = 168 ✓ (name 16, build id 16, 8 × u32 = 32, 13 × 8 = 104) |
| Piece record | 40 | 16 + 8 + 8 + 4 + 4 = 40 ✓ |
| Region A worst case | 4,096 | 4,096 ✓, but only at 14 modules × 3 pieces (M2) |
| Relocation descriptors | 126 × 32 = 4,032 | ✓ arithmetic, cap unexplained (N2) |
| Gate records | 8,192 × 32 = 262,144 | ✓, matches `hle.c:104` |
| Region B payload | 266,176 | 4,032 + 262,144 = 266,176 ✓ |
| Region B rounded | 278,528 | ⌈266,176 / 16,384⌉ = 17 pages = 278,528 ✓ |
| 288 MiB fixture `IMAGE_SIZE` | 0x12010000 = 288,177,152 | 0x12010000 = **302,055,424** ✗ (M3) |
| Front-patch span | — | 0x1000000 + 0x12010000 = 0x13010000 = 319,291,392, under the 512 MiB `MAX_VM_SPAN` ✓ |
| Balatro in 32 MiB, packed pieces | — | ≈ 20 MB image + 4 KiB + 278,528 ≈ 20.3 MiB ✓ |
| Balatro in 32 MiB, proposal's layout | — | 16 MiB gap + 14.7 MB `sdk` + 5.4 MB `main` + metadata ≈ 36 MiB ✗ (K1) |

## 8. Corrections required

1. **R1** — Pack pieces in the section; keep `patchDelta` guest-relative only; delete the `imageBase = patchPieceOffset + |patchDelta|` rule and redraw the front-patch example.
2. **R2** — Define the metadata length once (payload and region, or payload only).
3. **R3** — State that indexed modules must enter `g_loaded`/`g_mod` and be parsed by `parse_dynamic` before any symbol relocation, and delete the "host callback" as a design element.
4. **R4** — Drop relocation descriptors; validate `DT_RELA`, `DT_JMPREL` and `DT_RELR` in place.
5. **R5** — Re-base the design on `loader.c`: the index replaces `read_layout`'s and `register_gates`'s inputs and `map_image`'s section lookup, not the loader.
6. **R6** — Re-evaluate the separate link-time section reservation on the corrected premise.
7. **R7** — Fix the piece-record cardinality (M1).
8. **R8** — Correct the Region A sentence and give the capacity table (M2).
9. **R9** — Correct the section 8.2 decimal and define `vmSize` (M3, M4).
10. **R10** — Add the loader-derived validations: `patch.length ≤ |patchDelta|`, the back-patch triple, and `origOffset` alignment plus instruction-kind match (M5, M6).
11. **R11** — Convert gate returns to section offsets before any overlap test (M7).
12. **R12** — Make the reader accept versions 1, 2 and 3 with a migration order (M8).
13. **R13** — Either bring the below-SP spills into scope or explicitly record that the rewriter writes below SP and justify it (M9).
14. **R14** — Name the CRC-32 variant, fix the `hle.c` citation, and tighten `relocCount` to 42 (N1, N2, N3).

## 9. Is it safe to implement?

**No, not as written**, and not in the order section 11 proposes. Three answers to the self-review questions in section 11 are wrong:

- "Can the producer generate every field?" — the answer understates it: `roOffset`, `dataOffset` and `keyPageOffset` are not parsed at all (N9), not merely uninstructed.
- "Does the format match the vendored loader?" — no, on the front-patch layout (K1) and on `vmSize` for negative deltas (M4).
- "Does it preserve the executable model?" — yes for protection and segment count, but the layout in K1 does not fit the reservation, which is a layout failure even though it is not a protection failure.

**What can proceed independently, once corrected:**

- R1, R7, R8, R9, R10, R11, R14 are format-text corrections with no code dependency. They can be applied to the document and reviewed on their own.
- The signed-index writer and reader (Region A only, no gates, no relocations) is a self-contained change that the existing `ModuleEmbeddingTests` and `Scripts/module-layout-check` can both exercise.
- The `vmSize`, front-delta and `module_of` handling on the indexed side is testable against the existing fixture constants (`key_page 0x1200c000`, `patch −0x1000000`, `image_size 0x12010000`) today, without gates or symbols.
- The gate table is independent of relocation and can be added second, validated against `hle.c`'s "gate registered twice" and 8,192 rules.
- Symbol binding and `DT_RELR` must not be attempted until R3 and R5 are settled; they are the two places where the adapter and the loader genuinely diverge.

**Recommendation.** Correct the format (R1, R2, R7-R14), then rewrite the integration sections around R5 before any implementation. The binary format is close to right; the boundary it is being attached to is not. Implementing the proposal as written would produce a second loader that passes a synthetic fixture and cannot load the game the project exists to run — which is the same shape of failure the v1/v2 code already has.

## 10. Verifications not performed

No build, unit test, Darwin harness, workflow or device run was executed for this review, and no result is claimed for any of them. Every statement above is either a line of source in this repository or arithmetic shown in section 7. The CI status of `runtime/embedded-modules` at `e936c32` was not queried in this session; the three passing runs reported in [ACTIVE.md](ACTIVE.md) were not re-run and are not relied on here.
