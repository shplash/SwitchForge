# Embedded module loading

## Status
In progress on `runtime/embedded-modules`, based on PR #7 at `8e779a3abc7cccaaf69f5f4b7b3e3709aa8c591f`. The patch-alignment checkpoint is `632c793181d622a6e398e6e7d5c851dc28b5e1d5`. `main` remains at `5e8050253baca9dae3494f385a41c3d70c11c74b`. Use `docs/handover.md` for historical device evidence, not for current source or CI status.

## Objective and constraints
Get Balatro to its first frame using the vendored host. Keep one executable Mach-O segment and signed guest code in `__TEXT,__dmcode`. Game conversion, game data and keys stay on the phone. CI uses only synthetic inputs. Do not modify main or PR #7, or execute the synthetic guest. The Play preflight still refuses indexed games.

## Loader boundary
- `project.yml` builds `Host/host/loader.c`; the separate `Vendor/NXNNATIVE_REVISION` pin identifies an ignored full checkout. The vendored loader expects named text, writable and patch sections plus fixups and gates. It lacks the later upstream text/data page-separation check and calls startup `DT_INIT` in forward order. The loader and relocator are unchanged by the adapter.
- `DMMODIDX` v1 records contiguous stored ranges. `PATCH_OFF` is guest-relative. The Swift writer now extends the preceding non-executable stored piece with zero padding, by less than 16 KB, before any actual patch pages. Nonempty patches are page-aligned and keep their original page count. If v1 would require extending a nonempty patch just to make the stored size reach the guest offset, embedding refuses that layout. The legacy no-patch diagnostic encoding is unchanged.
- The C index reader still accepts the v1 storage contract; `ModuleLayout` checks which layouts are actually mappable. It verifies the aligned patch range and checks that any padding after the initialized extent is zero. `EmbeddedModuleMapping` copies only the validated initialized extent and remaps only the signed text and patch pages. BSS stays zero-initialized and non-executable. The test adapter still requires bounded MOD0 and dynamic tables, a null symbol table, two separate data/protection regions, relative-only RELA, and no gate records.
- The Darwin fixture uses the real writer, C reader and mapper, then calls the vendored loader's `read_layout`, `create_keys`, `install_key_page`, `parse_dynamic`, `register_gates` (empty sidecar), and `relocate`. It does not call legacy `map_image`, `load_modules`, or guest entry points. Its initialized extent now ends partway through a page; the test checks zero BSS after that byte as well as the signed patch, permissions, both relative relocations and teardown. The portable harness also rejects nonzero alignment padding.

## Verification
- The user reported that the four prior tests passed. Private Actions was checked again and returned 404; the previous Darwin and iPhone SDK steps were not independently confirmed. No new run ID or result was retrieved. The four tests were not manually rerun before making this change.
- The code push matches `.github/workflows/module-index.yml`'s branch and path filters. The affected checks are `bash Scripts/check-module-index.sh`, `bash Scripts/check-module-layout.sh --portable`, `--iphoneos` and `--darwin`. New assertions cover the aligned stored bytes, refusal of a v1 guest offset outside the stored extent, and the partially filled data page carried through the mapper. No compiler run, new CI verdict, iOS app build, IPA/signing, or device result was observed in this session. Actions: https://github.com/shplash/SwitchForge/actions?query=branch%3Aruntime%2Fembedded-modules

## Real-game blockers
- V1's `patchOffset <= imageSize` constraint still ties the guest's BSS/key-page end to the amount stored in `__dmcode`; a large BSS followed by a small patch cannot use the new aligned path. The current `NSORewriter` also reports SVC and system-register instructions without emitting the stubs and gate table, and does not establish complete x18 handling. The adapter does not support RELR, symbol relocations or front/back patch areas.
- The vendored Balatro profile describes LÖVE assembling its GLSL at runtime. iBuilder v0.1.8's `ibuilder-glvk` emits ABI 2 tables and per-stage MSL via in-process glslang/SPIRV-Cross; its static scan does not supply runtime GLSL. Patch 0538 is a reference for adapting the host's `gl_shaders.metallib` lookup to MSL source. No external code or dependencies were adopted.
- `RomFSIdentity.publish` makes `Documents/romfs.img` available in the converter's container. Mounting it from a separate installed game is not proven. BKTR merging remains unsupported.

## Immediate next action
Verify the changed synthetic checks, then version the module index to carry independent stored and guest extents. Prove a large synthetic BSS followed by one aligned patch page fits the existing reservation before adding real rewrite/gate inputs.
