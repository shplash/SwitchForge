# King conversion evidence — 2026-12-03

## Scope and conclusion

This audit separates historical real-dump processing, revision-scoped synthetic CI, and unverified device behavior. Source inspection began at `9eeabba`; subsequent probe changes through `6aacb68` do not establish a new conversion result. No game binaries or keys were uploaded to CI, and no conversion was run by this audit.

The earlier statement **“no real conversion ever occurred” was incorrect**. Saved reviews of the December 2, 2026 **07:09:49–07:10:09 UTC** log report successful King extraction and rewriting. Five real module outputs and fixup/gate sidecars were preserved in build `5F4CE03F-AC1D-4FA6-A7AE-E73AEE473640`. The exact source commit of that historical conversion is unknown. Granular old-log statements below are historical report evidence, not a fresh execution or an independent reparse of the original pasted log.

That run was **not a successful indexed King IPA**: it staged five modules, 125,091,840 stored bytes and 108 gate records, then refused `subsdk0` geometry before embedding. Fallback packaging produced a host/base app without game code. No reviewed evidence establishes a King-bearing indexed IPA, installed King modules, a King instruction executed on iPhone, or gameplay.

Current code narrowly accepts the evidenced empty trailing patches and valid 4-KiB guest DATA_OFF values. Static scalar checks of preserved artifacts are not a run of the current Swift producer, C reader, signed packager and runtime together. **The post-fix pipeline has not been run on those real King inputs.**

## Stages and remaining failure modes

| Stage | Historical real-King evidence | CI evidence and current gap | What could break |
|---|---|---|---|
| Import, keys and ExeFS | Saved reports describe successful package/key processing and ExeFS verification. Five real NSOs (`rtld`, `main`, `subsdk0`, `subsdk1`, `sdk`) survive in preserved artifacts. | Package/NSO fixtures use synthetic content. No current-pipeline King extraction run. | Wrong base/update/version selection, missing key generation or title key, corrupt/unsupported NCA, missing `main`, or incompatible module build. |
| RomFS and data image | Reports record IVFC verification, 37 files and image readback. Separate older build-70 records describe an image written/read on device. | Synthetic image/index/identity tests do not prove a current King filesystem mount. | Corrupt extraction, insufficient storage, mismatched data image, or placing the image in the converter container instead of the installed game app's Documents. |
| NxNative rewrite | Five actual `.patched.bin` outputs and fixup/gate sidecars exist; historical summaries report 108 gates and two outstanding sites. | Rewriter and producer fixtures are synthetic; current rewrite has not run on the King set. | Unsupported instructions, incomplete sidecars, relocation/patch geometry, or outstanding operations. The old outstanding count does not identify instruction kinds or prove safety. |
| Shader extraction/Metal | Historical supported scan found no shader programs. This does not establish that the game has none. | No King shader translation or game-specific Metal library is established. `game.win` exceeds the scanner's 64-MiB per-file limit. | Unsupported archive/GameMaker container, skipped large input, missing translation or runtime shader library. A built-in Metal smoke test is not game shader compilation. |
| Plan, index and embed | Historical conversion stopped before `EmbedPlanner.embed` and Mach-O writing. | Current synthetic fixtures cover empty patches/4-KiB layout and production loader behavior, not these King bytes. No post-fix King producer/reader run. | Invalid geometry, missing fixups/gates, section capacity/template mismatch, or producer/reader disagreement. The historical refusal is not a verified current refusal. |
| IPA and installed manifest | Historical fallback lacked embedded game code. | Successful run `47104533869` at `9eeabba` packaged a base IPA with zero-filled reservations and no game manifest. No indexed King package is evidenced. | Fallback masquerading as success, wrong section hashes/modules, manifest mismatch, signing/provisioning and target-container data placement. |
| Runtime and probe | No King runtime/probe report is established. | Signed Darwin loader fixtures execute a synthetic leaf returning `0x51a7`, not King instructions. Run `47123012973` at `6aacb68` passed its report tests and production-loader fixture; at inspection its separate mapping job remained queued. App run `47123012891` passed unit tests but failed app compilation, so it produced no IPA. | iOS mapping/signing constraints, wrong module build/bytes/protections, runtime HLE/graphics gaps or guest faults. None is resolved merely by an IPA existing. |

## Local inputs and conversion location

Conversion is implemented **on the phone in the SwitchForge app**, through its import/build pipeline, not by sending a game to GitHub Actions. The user supplies legally obtained matching local game package(s), the applicable base/update selection and valid `prod.keys` imported locally. Do not upload dumps, keys or private Apple signing material to CI.

The inspected UI recognized NSP/XCI and also advertised NSZ/XCZ, but the underlying compressed-container path was not implemented. Those extensions must be rejected explicitly as unsupported rather than advertised as working or allowed to fail deep in extraction. A supported extension alone does not prove the selected title/version/module build is suitable for the fixed King probe.

A successful current link must create the v3 code index, gate section and installed manifest in the exported IPA. The matching game-data image remains separate and must be copied to the **installed game app's** Documents for normal Play. The diagnostic probe intentionally does not require RomFS or decryption keys in that installed app. Signing, sideloading, installation and an iPhone 15 Pro Stage A/B report are separate checks, not covered by synthetic CI.

## Build and Library truthfulness

At the audited revision, link success logs `The game's code is in the executable:` with module build IDs and v3/gate counts; packaging logs `Installed game manifest written`. These describe data written, not execution. The package summary also contained an unconditional contradictory `carries no game code` paragraph even for a successful embed. That defect is tracked separately for correction.

Library originally showed imported identity, compatibility and last-built time, not live embedded-code verification. None of those, a green stage, or an IPA's existence proves King is embedded. The requested installed-game indicator must be derived from the installed manifest, live v3/module/gate checks and live reserved-section hashes. Keep that status distinct from an exported IPA's contents and from actual probe/game execution.

## Evidence and revision boundaries

- App run **47104533869**, exact `9eeabba`: 626 XCTest cases passed; device app build, base IPA packaging and vendored iPhoneOS compilation passed. It is not a King conversion.
- Module run **47099850183**, `a267c58`: synthetic producer/reader, signed ARM64 loader and mapping checks passed. It is not an iPhone/King run.
- Module run **47120824532**, `264df63`: report-failure tests and signed synthetic loader/mapping checks passed.
- App run **47123012891**, `6aacb68`: unit-test step passed; app compilation failed on missing generated profile macros. No packaged IPA. A later fix and its CI must be reported separately.
- Local historical evidence is preserved in `switchforge-audit/reports/king-watching-log-review.md`, `real-game-geometry.md`, and `switchforge-king-20261202/reports/build-5F4CE03F-empty-patches.md` under the shared evidence store, with selected-file hashes/CRCs beside the preserved build.

No claim of current real-dump conversion, Apple-trusted signing, installation, King mapping, King guest execution, first frame or gameplay is made. The next decisive evidence is a successful final app CI run followed by an actual King-bearing installation and the user's saved iPhone 15 Pro probe report.
