# King remap hardening — 2026-12-04

Branch: `runtime/king-first-launch`. Item 4 only. Implementation began at `703f61a` with concurrent parent work preserved; parent integration follows rung-2 commit `6dabc38`. Per-item commit and final CI evidence live in `handover/ACTIVE.md` and the central SwitchForge Progress note.

## Changes

- `Host/host/loader.c`: `remap_at` requires `cur == need`, rejects insufficient maximum permissions, and fails closed if narrowing an overbroad maximum to `need` fails. Diagnostics include unexpected current bits. Both signed mapping paths cap the anonymous reservation at RW before any copies/remaps. `install_key_page` retains its existing write/verify/current-R ordering and then caps the maximum at R on the iOS path.
- `Scripts/indexed-loader-check/check-remap.py`: portable C matrix compiles the actual production `remap_at` function extracted from `loader.c`. It checks 514 combinations of exact/missing/extra current bits, maximum permissions, remap/address errors and maximum-protection failures. This is a protocol test with mocked Mach calls, not Darwin VM execution.
- `Scripts/check-indexed-loader.sh`: runs that matrix before the native-host guard and classifies maximum-protection failures as platform mapping failures.
- `Scripts/indexed-loader-check/loader.c`: requires exact current and maximum protections across fixture regions and checks refusal to add W to text/patch, X to data, or W/X to keys. Retains full expected-byte comparison including its post-seal RELATIVE relocation.
- `Scripts/nso-rewriter-check/loader.c`: mapping-test harness only, not rewriter implementation. Requires exact current/max and failed escalation, retaining its trailing/front-patch relocation checks. Adds an opt-in syntax-check guard analogous to the indexed harness.

## Protection contract and ordering

| Region | Current | Maximum |
| --- | --- | --- |
| Remapped text and nonempty front/trailing/back patch pieces | RX / `0x5` | RX / `0x5` |
| Initialized W, data, sparse BSS, remaining anonymous reservation | RW / `0x3` | RW / `0x3` |
| Installed key page, after all key writes and validation | R / `0x1` | R / `0x1` |

`map_index_image` bounds/reserves the image, caps anonymous maximum RW, remaps signed text, copies W into anonymous RW memory, remaps nonempty patches, then installs/seals keys. `load_modules` subsequently parses/registers all modules before `relocate`; data is never sealed R or made executable. The legacy signed mapper keeps its RW COW W remap and the same key ordering. NRO reload/reset/rebind writes remain in data before the key page. `install_fps_state` writes separate state after the key page, still RW. The non-iOS anonymous-code mapper is unchanged.

The probe must expect data maximum **RW (`0x3`), not `0x7`**. Probe/report/execution files were not edited by this item. Parent edits to `register_index_gates` in the shared loader are not part of item 4 and were left intact.

## Executed checks

- `python3 Scripts/indexed-loader-check/check-remap.py`: PASS, 514 production-function cases; compiler flags `-std=c11 -Wall -Wextra -Werror`.
- Apple-target `clang -fsyntax-only` for `Host/host/loader.c`, `Scripts/indexed-loader-check/loader.c`, and `Scripts/nso-rewriter-check/loader.c`: PASS with `-target arm64-apple-ios26.0 -isysroot /var/minis/shared/ios-sdk-20261201/theos-sdks/iPhoneOS16.5.sdk -std=gnu11 -Wall -Wextra -Werror -Wno-unused-function -Wno-deprecated-declarations`, temporary generated `game_profile.h`, and the fixture compile-check defines. This uses an older available SDK for syntax only.
- Final Apple ARM64 object compilation of the same three files: PASS using those flags plus `-mcpu=apple-m1 -O1 -c`, with `-DSWITCHFORGE_INDEXED_COMPILE_CHECK -DSWITCHFORGE_MAPPING_COMPILE_CHECK`. Objects retained in `/tmp/switchforge-remap-objects.eOpGed`; this is cross-compilation, not a native link/run.
- C-only commands from `Scripts/check-module-index.sh`: PASS, DMMODIDX v3 codec 113 checks; module-source adapter 64 checks, compiled `-std=c11 -Wall -Wextra -Werror`.
- `bash Scripts/check-sources.sh`: PASS, all source checks.
- `bash -n Scripts/check-indexed-loader.sh` and `git diff --check`: PASS.
- `bash Scripts/check-indexed-loader.sh`: portable matrix PASS, then expected exit 69: native arm64 Darwin/Xcode/codesign unavailable. No signed mapping or guest execution occurred locally.
- Initial direct macOS-target syntax attempt with the iOS SDK failed first on incompatible sysroot and then on the native-fixture guard; the explicit syntax-only guard enabled the successful iOS-target check without altering runtime requirements.

Both pre-existing script mode changes remain `100755` in the index versus `0644` in the worktree. Their content hashes still equal the index: `build_ipa.sh` `57a16dbc237f775926c9863079f26a1a625e52ba`; `compile_check.py` `4925cc600330184fa59fff4b6e2258d06322d8d0`.

## Remaining evidence

Run `bash Scripts/check-indexed-loader.sh` and `bash Scripts/check-nso-rewriter.sh` on native arm64 Darwin with 16-KiB pages after parent integration. Their new exact maxima, failed-escalation checks and existing relocation/controlled-leaf assertions are not runtime-verified here. No current CI, app build, iPhone, King instruction or gameplay success is claimed. No probe, x18 scanner/rewriter, ACTIVE, README, project YAML, device control or reviewer API was changed/invoked by this item.
