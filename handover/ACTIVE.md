# Embedded module loading

## Status
In progress on `runtime/embedded-modules`, based on PR #7 at `8e779a3abc7cccaaf69f5f4b7b3e3709aa8c591f`. Main remains `5e8050253baca9dae3494f385a41c3d70c11c74b`. The three check runs on the PR #7 head were green. Test and skip counts were not available from check summaries. The stable, historical handover is `docs/handover.md`; use source and CI over superseded sections in that file.

## Objective and constraints
Get to Balatro's first frame using the vendored host, starting with the reserved-section loader boundary. Keep one executable Mach-O segment and all game-specific conversion on-device. CI uses synthetic data only. Do not change main or the PR #7 branch.

## Loader contract
- `project.yml` builds `Host/` into the app. `Vendor/NXNNATIVE_REVISION` at `a2b819fd787a7370776edce5936e6a9577961150` is for the separate, ignored `Vendor/NxNative` checkout. Its loader blob `bba755075bad9be8a047e689d100fb1ab2fbee3c` is not the app's loader blob `ce63ce79cd8e5d8d2193fe9809bd245915e95ae2`.
- The vendored loader and upstream `033793f0` both use named text, writable and patch sections plus fixups and gate sidecars. Neither reads `DMMODIDX`. The vendored loader also lacks upstream's 16 KB text/data separation check and calls startup `DT_INIT` in forward rather than reverse order. The remap and relocation machinery were not changed.
- See `ModuleManifest.swift` for the v1 wire records. The producer subset validated by `ModuleIndex.c` has three consecutive pieces per module: `__dm<name>x0` (text), `__img` (data), `__dm<name>x1` (patch), with flags 1/0/1 and zero reserved fields. `imageBase` and piece offsets are relative to `__dmcode`. `imageSize` is the sum of stored piece lengths; `textEnd` and `patchOffset` are guest-relative. `EmbedPlanner` page-aligns each module, not each compacted piece, and can add padding to the last piece. A valid index is therefore not a VM layout contract.
- `NSORewriter` reports SVC and system-register sites without emitting matching stubs. Before enabling boot, establish page-safe signed text and patch ranges, independent writable data and BSS extents, and matching rewriter metadata and gates. Validate `MOD0`, dynamic tables, relocation targets, and gates before handing them to existing relocation code.

## Shader and data findings
- iBuilder v0.1.8 at `354bc7d93f129e82ae4a50843f1714d2ded350a1` uses glslang and SPIRV-Cross in-process. `ibuilder-glvk/src/gl.rs` hashes exact GLSL source bytes before its transforms, writes ABI 2 reflection rows, and emits per-stage MSL source. Its static scan does not capture GLSL generated during play; the vendored Balatro profile explicitly describes LÖVE assembling its sources at runtime. That profile's play claims are about upstream, not SwitchForge.
- SwitchForge's `hle_gl.m` hashes the source and looks up the key and stage, but loads a `gl_shaders.metallib`. iBuilder's MIT patch `0538-gl-vk-msl-source-libraries.patch` changes that lookup to fall back to one `.metal` file per function, compiled on-device. The GL portion is a reference for this host, not a drop-in patch: the surrounding source differs. Validate table ABI and generated LÖVE inputs separately. No external code or dependencies were added.
- The package stage already calls `RomFSIdentity.publish` to make `Documents/romfs.img` available in the current app container. Mounting it from a separately installed per-game app is not proven. BKTR merging remains unsupported; the Core Keeper extraction log does not prove update support.

## Changes and verification
`beb1b2b` adds the C reader, the loaded-image preflight, and `Scripts/check-module-index.sh`. `78f9615` handles full-width section names, tightens alignment and empty-header checks, and adds a targeted Linux workflow. The preflight refuses indexed images with an explicit reason before the legacy loader; unindexed images retain the existing path. The harness feeds a synthetic Mach-O produced by the Swift writer to the C reader and checks ranges, bytes and rejection cases. The branch check is configured but its result was not available through this session's GitHub connection; the browser returned 404 for the private Actions view. No new app build, IPA validation, iPhone or game run was verified.

## Immediate next action
Read the branch's Swift/C workflow result, then use the same boundary to prove one signed synthetic module maps through the existing loader with aligned code pages and non-executable writable data before enabling indexed relocation.
