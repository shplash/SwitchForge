# Embedded module loading

## Status
Work is on `runtime/embedded-modules`, four local commits ahead of `e936c32ec8639eddcc87f940a6a7ed46a5dd4019` and tracking `origin/runtime/embedded-modules`. The three handover documents (`DMMODIDX-v3-design.md`, `DMMODIDX-v3-independent-review.md`, `DMMODIDX-v3-revised-design.md`) and this status update are committed locally; **nothing was pushed**. `main`, PRs and the other branches were not changed. Goal: first frame of Balatro (fallback: The King is Watching) on iPhone 15 Pro. Guest code must be embedded before signing in the single executable segment; conversion, game data, and keys stay on the phone. **Indexed Play is still blocked.**

## Implementation checkpoint
- Stage 1 of the revised design is in source: `ModuleIndexV3.h/.c` defines and validates the 64-byte header, 144-byte module records and packed 40-byte piece records; `ModuleIndexV3Write.h/.c` encodes the same layout and checks its own output with the reader. `Scripts/module-index-v3-check/main.c` exercises trailing, front and back patches, capacity boundaries and malformed records; `Scripts/check-module-index.sh` compiles and runs it.
- The codec and its harness were committed locally in `9582358`; the three design documents were committed in `474e868`. Nothing was pushed. No compiler or test was run here, so the harness result is unverified. Loader hooks, producer integration, gate records, the below-SP spill fix and device validation are not done; this is not an indexed Play path yet.

## Converter checkpoint
- The converter's rewrite stage calls `NSORewriter.rewriteForNxNative` on the extracted NSOs. `NSORewriteArtifacts` requires `main`, rewrites the supported module names one at a time, checks the 8,192 process-wide gate budget, and publishes the patched bytes and both TSVs together in `Builds/<job>/rewrite-nxnative/`. A cancellation or error before publish cannot publish a partial set. The staged files are excluded from iOS backup and are not in the IPA.
- Stubs cover SVC, CNTPCT/CNTVCT, and TLS/TLR, including the virtual x18 slot for those instructions. The producer uses a separate compact front-patch file for large BSS. It checks branch and ADRP reach and refuses unsupported register forms. It is not a full code or dynamic-table validator.
- The converter explicitly skips the legacy link stage for these artifacts; normal packaging may still produce a host-only IPA. The app has no path from the loose sidecars into the runtime. The DMMODIDX v1/v2 writer, existing mapping adapter, and Play preflight are unchanged.
- NxNative's MIT licence and attribution are recorded at the pin `a2b819fd787a7370776edce5936e6a9577961150`. No iBuilder code or dependencies were adopted.

## Verification
- [Check NSO rewrite ABI](https://github.com/shplash/SwitchForge/actions/workflows/nso-rewriter.yml) stages two synthetic modules through the converter helper and tests cancellation. The fixture links their code, fixups and gates into a single-executable-segment Mach-O, ad hoc signs it, and selects the vendored `loader.c` iOS mapping branch on arm64 Darwin. It exercises the real `read_layout`, `map_image`, thread-slot installation, `register_gates` parser and relative relocator, including a 288 MiB BSS. No guest code or gate handler is called. These are named sections for the vendored ABI, **not** proof of gated DMMODIDX mapping from `__dmcode`.
- A local JavaScript reference check passed 32/32 assertions for fixture sizes, signed gate offsets and B/ADRP targets under a nonzero base. Those are geometry assertions over synthetic constants, not Swift execution, unit tests or game execution.
- No local test or compiler was run in this checkpoint, and `github_checks` reported no check results for `e936c32`. The three Actions runs reported as passing for the branch were not rerun here. No physical-device or game-boot execution has been claimed or observed.

## Independent audit findings
- Front-patch geometry is not bound to the signed index. `EmbedPlanner.plan` parses `PATCH_OFF` as `UInt64`, so a negative offset from `rewriteForNxNative` cannot be read as hex. Its v2 index keeps `patchOffset >= 0` and treats the last piece as the executable patch after the stored image; the converter's front patch is a separate zero-padded file before the guest base.
- Gate records are absent from the index and rejected by the mapper: `ModuleLayout.c` refuses any metadata with `gate_count != 0`. The signed fixture therefore uses the vendored named-section ABI with loose sidecars, not the app's index/mapping path.
- With gates excluded, `ModuleLayout.c` validates only relative RELA relocations and a null symbol table; `ABS64`, `GLOB_DAT`, `JUMP_SLOT` and `DT_RELR` in the real vendored loader are not validated or handled by the indexed path.
- The converter's `NSORewriter` handles only specific SVC, counter, TLS/TLR and exclusive-access patterns; other x18 uses, stack adjustments and dynamic tables are reported as outstanding, not rewritten. `outstandingSites == 0` on the synthetic fixture is not evidence for a real NSO.
- The Play path is intentionally closed: `HostRuntime.prepare` refuses a nonempty index, and `ConverterPipeline.runForConverter` skips the link stage. The converted sidecars have no path into a signed executable.

## Proposal
[DMMODIDX-v3-design.md](DMMODIDX-v3-design.md) specifies the proposed signed index; [DMMODIDX-v3-independent-review.md](DMMODIDX-v3-independent-review.md) is the hostile review of it. Both are design only; no source was changed. **Status: not safe to implement as written.** The review finds one load-bearing flaw (the front-patch section layout cannot describe two modules and exhausts the 32 MiB reservation before any code), plus contradictions in `metaLength`, an unusable host bind callback, a redundant relocation-descriptor table, and a parallel mapper that cannot load a real module. Corrections R1-R14 are listed in the review. Symbol-bearing relocations and guest-entry state remain explicit blockers.

## Revised proposal
[DMMODIDX-v3-revised-design.md](DMMODIDX-v3-revised-design.md) supersedes the rejected design above. It re-bases v3 on the existing vendored loader: packed pieces in `__dmcode`, signed `PATCH_OFF` kept guest-relative, gates in a second link-time `__TEXT` section, no relocation descriptors, no host bind callback, and the index supplying the inputs to `read_layout`, `map_image` and `register_gates` inside `load_modules`. It resolves K1-K5 and R1-R14 explicitly. **Status: still blocked, with the correct architecture.** Remaining blockers are three small input hooks in vendored `loader.c`/`main.c`, producer work, the below-SP spill defect in `NxNativeStubs`, and the untested device section lookup. Stage 1 implements only the index codec; no loader hook, producer or device test has been run.

## Next checkpoint
1. Verify Stage 1: run the C codec check and fix any compile or assertion failure before adding more code.
2. Add the three input hooks in `loader.c`/`main.c` and the producer step that fills v3 records from the converter's sidecars; validate the signed fixture through that exact path before considering Play.
3. Then handle guest-entry register state and relocation coverage against the vendored loader: x18 slot handling, stack/frame alignment, host thread startup, and `ABS64`, `GLOB_DAT`, `JUMP_SLOT`, `RELATIVE` and `DT_RELR` with symbol bounds.
4. Later: prove the installed game's RomFS mount and Balatro's runtime GLSL path. No shader work was done here; BKTR merging is still unsupported.
