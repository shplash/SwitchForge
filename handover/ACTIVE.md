# Embedded module loading

## Status
In progress on `runtime/embedded-modules`, based on PR #7 at `8e779a3abc7cccaaf69f5f4b7b3e3709aa8c591f`. Main remains `5e8050253baca9dae3494f385a41c3d70c11c74b`. The three check runs on the PR #7 head were green. Exact test and skip counts were not available from check summaries. The stable, historical handover is `docs/handover.md`; use source and CI over superseded sections in that file.

## Objective and constraints
Get to Balatro's first frame using the vendored host, starting with the reserved-section loader boundary. Keep one executable Mach-O segment and all game-specific conversion on-device. CI uses synthetic data only. Do not change main or the PR #7 branch.

## Source findings
- The vendored `loader.c` (blob `ce63ce79cd8e5d8d2193fe9809bd245915e95ae2`) and upstream `033793f0` both use named text, writable and patch sections and sidecar fixups/gates; neither reads the index. The vendored version also lacks upstream's 16 KB text/data separation check and runs startup `DT_INIT` forward rather than in reverse. Do not change init or relocation behaviour without an independent fixture.
- `DMMODIDX` v1 describes a contiguous **stored** image per module, not its VM span. `PATCH_OFF` is guest-relative; the patch piece's own section-relative offset is where compacted bytes were stored. The Swift producer trims initialized data and may pad the last piece. Thus an executable-flagged range is not proof of page alignment or that all its bytes belong to a patch. The new reader does not grant permissions or pass the ranges to the relocator.
- `NSORewriter` reports SVC and system-register sites without writing the matching stubs. Finish rewrite metadata and page-safe placement before enabling the indexed boot path. Validate `MOD0`, dynamic tables, relocation targets, and gates before handing them to the existing relocation stage.
- iBuilder v0.1.8 `ibuilder-glvk/src/gl.rs` produces GLSL hash/stage-keyed ABI 2 tables and MSL source via in-process glslang and SPIRV-Cross. SwitchForge's `hle_gl.m` currently loads a `gl_shaders.metallib`; inspect iBuilder patch 0538 for a source fallback. iBuilder's static discovery does not capture runtime-generated LÖVE shader source. Source reuse, licence verification, and game shader coverage are not complete.

## Changes and verification
The C reader checks canonical three-piece Swift output. The runtime preflight reads the loaded reservation and stops indexed images with an explicit reason before the legacy loader. Unindexed images retain the existing path. `bash Scripts/check-module-index.sh` runs the actual Swift writer and C reader with synthetic input. This checkpoint has no new CI, iPhone, or real-dump result recorded.

## Immediate next action
Run the Swift/C check, then build a signed synthetic fixture on device with an aligned patch page, separate non-executable data, and matching layout metadata; prove that the host can map it before enabling relocation for indexed images.
