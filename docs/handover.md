# Handover

Written to be the first thing read by whoever picks this up next. It records where
the repository actually is — not where the roadmap would like it to be — the one
unverified fix in the tree, and the order the work has to happen in. Nothing here is
a plan for later; everything is either a fact about the tree or an instruction about
the next action.

## The requirement, and its hard edges

The product is an iPhone app that takes a Switch game dump and produces an
installable IPA **on the phone**. No Mac, no PC, no remote converter, no cloud
processing. GitHub Actions may build, test and package SwitchForge itself; it may not
do game conversion on the user's behalf.

Everything else follows from that:

- The app cannot `exec` anything. A tool that only exists as a binary is bytes, not a
  tool.
- The app cannot link with a compiler at run time. The game's code therefore has to
  be written into an already-linked executable by the app itself.
- Game data must not go into the IPA. A 15 GB game must be a separate image the app
  writes and the host reads.

## Where the repository stands

- Repository `SwitchForge`, remote `origin`
  (`https://github.com/shplash/SwitchForge`), branch `main`.
- `85f3c84` (the CTR fix) and `0e2e90a` (these notes) are on `origin/main`. **CI for
  `0e2e90a` FAILED** (job `131674004132`, run `43360933993`, `Run the unit tests`,
  exit 65): 207 tests, 3 failures, all in `NCADecryptorTests` and all caused by the
  fix having changed the CTR counter rule without updating the tests that still
  encoded the old one — `testStandardCTRSectionDecryptsAndVerifies` and
  `testRightsIDNCADecryptsOnlyThroughTheTicket` called `decryptSection` without the
  NCA base (so the counter was wrong), and `testEachLinkOfTheChainMatchesTheFixtureForCTR`
  built its expected counter from the package offset. This is a test defect, not a
  product defect: the production path in `ExeFSExtractor`/`RomFSExtractor` already
  passed the base.
- The follow-up commit makes `ncaBaseOffset` a **required** argument everywhere (no
  default), rejects a section that starts before its NCA, checks the counter
  arithmetic for overflow, corrects the stale "absolute offset" comments and docs, and
  adds `App/Tests/CTRCounterTests.swift` with ground truth independent of the code
  under test. Its CI result is the thing to read next; it has not been read yet.
- **No IPA exists for the current tree.** The most recent attached IPA predates
  `85f3c84`, so it still contains the CTR bug. Anyone testing today is testing the
  bug.
- No pull requests, no branches other than `main`.

## The next action, in order

1. Read the CI result for the follow-up commit (`github_checks`). Do not assume it
   passed. If it fails, read the log, fix the cause, push again.
3. Only after it is green: attach nothing, change nothing, and ask the user to rerun
   `The King is Watching [0100F2B023A26000][v0].nsp` on the phone with the new IPA.
4. Read the diagnostics log from that run before drawing any conclusion. Expected, if
   the fix is right, in the log for section 0:
   - `offset in the NCA 0x4000`, `NCA starts at 0xb90`, `file offset 0x4590`;
   - a candidate labelled `the ticket's title key (via titlekek_0f, the NCA's
     revision)` accepted with AES-CTR;
   - the master hash matching, then every ExeFS file verifying on read-back.
5. If section 0 still fails, the next thing to doubt is not the counter but the
   title key derivation for master key revision 15 — and the log now says which
   revision produced the key, which is the fact needed to tell those apart.

## The fix that is in the tree but not proven

The reported failure was real and specific:

- Device iPhone16,1, iOS 27.0.1, app 0.1.0 (65).
- Package `The King is Watching [0100F2B023A26000][v0].nsp`, 601,062,166 bytes.
- Program NCA `19afad025f09a133af4425cf91ddb7fb.nca`, 599,703,552 bytes, rights ID
  present, master key revision 15, key area index 0, starting at package offset
  `0xB90`.
- The app reported that no key and cipher combination reproduced section 0's master
  hash.

**The keys were not wrong. The counter was.** `enabledSections` returns offsets in the
package, which is right for reading and wrong for AES-CTR: hactool's
`nca_section_fseek` calls `nca_update_ctr(ctx->ctr, ctx->offset + offset)` where
`ctx->offset` is `media_to_real(media_start_offset)` — a number relative to the NCA.
The reader passed the package-absolute offset, so for an NCA at `0xB90` every counter
was `0xB9` blocks out and no section could ever decrypt.

The evidence is in the report's own numbers: subtract `0xB90` from the three section
offsets and they become contiguous and end exactly at the NCA's size —
`0x4000..0x1C000`, `0x1C000..0x20584000`, `0x20584000..0x23BEC000`.

What changed in `85f3c84`:

- `App/Sources/Backend/Package/SectionReader.swift` derives `sectionOffsetInNCA` from
  a required `ncaBaseOffset` (it was `counterBaseOffset`, optional, defaulting to the
  file offset — the default is gone), and `readCTR` uses it plus `alignedStart`.
  AES-XTS is untouched: its tweak
  counts `0x200`-byte sectors from the section's own start, which is what hactool
  does.
- `App/Sources/Backend/Package/NCADecryptor.swift`: `decryptSection` takes
  `ncaBaseOffset` and derives `counterBase = section.offset - ncaBaseOffset`.
  `sectionKeyCandidates` was also split along the line hactool splits on — a
  rights-ID NCA uses the ticket's title key with CTR and does not read the key area
  at all; an NCA without one reads key area entry 2 (CTR) or entries 0+1 (XTS) — and
  `titleKeyCandidates` tries the **NCA's** master key revision first, then the
  ticket's, naming which one produced the key.
- `ExeFSExtractor.swift` and `RomFSExtractor.swift` pass the NCA's base offset.
- `App/Tests/Fixtures/SyntheticPackage.swift` now encrypts CTR sections NCA-relative.
  This matters more than it looks: the fixture used to encrypt with
  `ncaOffsetInNSP + sectionOffset`, the same wrong rule the reader used, so the two
  agreed and every test passed while a phone failed. The existing CTR tests are now
  a regression test for this bug rather than a proof against it.

**Unverified.** No CI run, no device run, no real-dump run has exercised `85f3c84`.
It is a well-argued fix, not a demonstrated one.

## What "done" is allowed to mean

Six categories, kept apart everywhere in this project because they get confused
constantly:

| Term | Meaning |
|---|---|
| **In source** | The code is in this repository |
| **Compiles** | CI compiles it for the device |
| **Unit-tested** | `App/Tests` exercises it with synthetic fixtures, in CI |
| **Reference-checked** | Its format rules were compared with an independent implementation |
| **Device-tested** | It ran on a physical iPhone |
| **Real-dump-tested** | It ran against an actual dump, and its output was checked |

Two further rules the user set, and which the project has already been caught
breaking once:

- Never report a stage as succeeded without its output. `Scripts/check-sources.sh`
  refuses a `.done` note for a stage that produced nothing.
- A synthetic fixture proves only that the fixture and the reader agree. Where it
  matters, the rule has to be checked against hactool's own headers, field by field.
  That is what caught nothing here — the CTR rule was checked against hactool too
  late, after a phone had already failed.

## Stage status

| Stage | State | Notes |
|---|---|---|
| Read package headers (NSP, XCI, NSZ, XCZ, NUP) | in source, unit-tested, device-run | |
| Summarise `prod.keys`, check keys against a package | in source, unit-tested, device-run | names only, never values |
| Decrypt ExeFS (Program NCA section 0) | in source, unit-tested, device-run — **real dump failed, fix unverified** | see above |
| Decrypt RomFS (Program NCA section 1) | in source, unit-tested, reference-checked | never device-run |
| Write the game-data image (`DMROMFS1`) | in source, unit-tested | never device-run |
| Read a game-data image at run time | in source, unit-tested (reader only) | host filesystem layer missing |
| Merge a game update (BKTR) | not built | must be a virtual filesystem over two sections, not a rewrite |
| Read an XCI game card image | not built | |
| Rewrite modules | not built | port of ~2,069 lines of Python over Capstone + per-game data |
| Split and translate shaders | not built | translator is a .NET NativeAOT binary; see below |
| Compile MSL on device | in source, device-run | `MTLDevice.makeLibrary(source:)` |
| Parse and validate a Mach-O | in source, unit-tested | |
| Append a segment, rewrite load commands | in source, unit-tested, **proven in CI on a real executable** | `otool` and `codesign` both accept the result |
| `getsectiondata` finds an appended section | built, packaged as a second IPA | **never sideloaded** — this is the gate |
| Generate the app executable | designed, not built | |
| Package and sign the IPA | CI does it for SwitchForge itself | not for a game |

## The gate, and why nothing else matters first

Whether an app can append its own code to a signed, already-linked executable and
still be loaded by iOS decides whether the product can exist. Everything else is
worthless if that fails.

What is already proven, in CI, on the executable that job built: the writer appends
`__DMPOCT,__dmpocx0` (`53 57 46 4F 52 47 45`, "SWFORGE"), `__DMPOCT,__dmpocx1` and
`__DMPOCW,__img`; `__LINKEDIT` is kept last in the file by moving its bytes up by the
gap the new segments occupy and patching every load command that points into it; and
`otool` and `codesign --verify --deep --strict` both accept the result
(`valid on disk`, `satisfies its Designated Requirement`).

What is not proven: that iOS loads such an executable and that
`getsectiondata("__DMPOCT", "__dmpocx0")` returns those bytes on the device.
`SwitchForge-machotest.ipa` exists for exactly that run, and Settings › Executable
performs the check. **Nobody has sideloaded it.** Until someone does, the gate is
open.

The structural problem, recorded in full in
[executable-generation.md](executable-generation.md): upstream's `loader.c` looks up
`__TEXT,__dm<name>x0`, but a section's `segname` must name the segment holding it, so
a section appended at the end of the file cannot live under `__TEXT` without
extending `__TEXT` over every later segment. SwitchForge gives the game's code its
own executable segment and, because it will build its own host from vendored sources,
changes the host's lookup to that segment's name. The alternative — a placeholder
region reserved inside `__TEXT` at template-build time — costs a template as large as
the reservation, for every game.

## Decisions already made, not to be relitigated

- **Native Swift ExeFS and RomFS.** No extraction dependency was added. The
  alternative was a wrapper over a C library, which buys nothing on device.
- **The game-data image is upstream's `DMROMFS1` layout**, so a vendored host mounts
  it unchanged: 32-byte header, file bytes, then 24-byte index entries and a name
  pool, index written last so a truncated copy is refused rather than mounted.
- **No linker, no SDK, no proprietary binary shipped.** The game's sections are
  appended to a template this project's CI builds once.
- **MIT.** The project was relicensed from GPL-3.0 to MIT (the same licence as
  nxnative) because the licence had not been decided and the choice was the agent's.
  The consequence is real and must be respected: **GPL runtime backends cannot be
  linked in** — that rules out LinuxRunner, Kernarium and Henge as vendored
  components.
- **The app IPA is attached to the draft `builds` release before the executable
  experiment runs**, so a failing experiment never costs the user the IPA.

## What upstream is, measured rather than assumed

From `docs/reference/packing.md` and `dm/tools` at upstream `0c07813`:

- The two tools that do real game work — `dmsh_xlate` and `nx_extract` — are
  **committed .NET NativeAOT native executables**, universal arm64/x86_64, embedding
  Ryujinx's shader library and LibHac, about 49,000 lines between them.
- An iOS app cannot `exec` them. Each would have to become a **static library linked
  into the host**, which means NativeAOT building for `ios-arm64` and LibHac running
  under .NET on iOS — a build-engineering project of its own, done in CI, not on the
  phone.
- `patch_nso.py` is 2,069 lines of Python over Capstone 5, plus `nso.py`,
  `nso_asm.py` and a per-game `patches.py` supplying build IDs, cuts and observation
  gates. Each rewrite it performs is a rule about how Apple's kernel differs from
  Horizon, and every one was found by a game failing.
- **Consequence for the product, stated plainly: the on-device half cannot include a
  general-purpose shader translator** unless the translator is linked in as a library
  built once by CI. Translating shaders ahead of time on a build machine would put
  derived game data through CI, against the requirement.

## Traps that have already cost time

- **A fixture built to match the reader proves nothing.** The CTR fixture encoded the
  same wrong rule as the reader; every test passed; a phone failed. When a rule is
  load-bearing, check it against hactool's headers or source, not against this
  project's comments.
- **`codesign` strict validation.** An appended segment that leaves `__LINKEDIT` not
  last makes the main executable fail strict validation, even though `otool` reads
  the file happily. The writer now checks the layout itself.
- **The CI concurrency group can be held by an orphaned run** that no runner will
  ever receive a cancel for, and every later push then queues behind it without
  registering a check. The escape hatch is bumping the group suffix in
  `build.yml`; it is at `switchforge-ipa-v5`.
- **`xcodebuild test` can print failures and then hang.** Both workflows wrap it with
  a step-level timeout for that reason.
- **Large games cannot be one IPA.** Tears of the Kingdom is 372,660 entries packed
  whole and iOS refuses it with `PackageExtractionFailed`; 300,000 files copied
  through Files exhausts the phone's file service. The archive image is the answer,
  not a bigger zip.
- **The memory entitlement is a packaging requirement.**
  `com.apple.developer.kernel.increased-memory-limit` must be in the signature the
  sideloader keeps, or a large game is killed by jetsam.

## Where the code is

- `App/Sources/Backend/Package/` — the format work: `PackageScanner`, `PFS0`,
  `NCAHeader`, `KeySet`, `NCADecryptor`, `SectionReader`, `AESCTR`, `AESXTS`,
  `IVFC`, `RomFS`, `ExeFSExtractor`, `RomFSExtractor`.
- `App/Sources/Backend/Archive/GameDataArchive.swift` — the `DMROMFS1` writer and
  reader.
- `App/Sources/Backend/MachO/` — `MachO` (parse and validate), `MachOWriter` (append
  segments, rewrite load commands), `MachOSelfTest` (the device-side
  `getsectiondata` check).
- `App/Sources/Backend/Diagnostics.swift` — the build log: streaming, bounded
  (`tailLimit = 4_000`, `maxFileBytes = 64 MiB`), structured by category, never
  formats key bytes, records NSError domain and code.
- `App/Sources/Backend/BuildPipeline.swift` — the stages, in order, with the log at
  every boundary and error path.
- `App/Sources/Model/AppModel.swift` — build lifecycle, log paths, the diagnostics
  report.
- `App/Sources/Views/DiagnosticsView.swift`, `BuildsView.swift` — the "Full
  diagnostics" screen, with an Everything / Problems-only filter and share.
- `Scripts/check-sources.sh` — source checks that run in CI, including the log's
  streaming, bound, close and no-key-bytes rules.
- `.github/workflows/build.yml` — build, tests, Mach-O experiment on the real
  executable, app IPA attached, machotest IPA built and attached.
- `docs/compatibility.md` — the honest per-stage table. `docs/roadmap.md` — the order
  of work. `docs/executable-generation.md` — the gate in full.
  `docs/troubleshooting.md` — what to look at when a build stops.

## Documentation that is now behind the code

Fix these when touching the area, not before; they are known and deliberate:

- `docs/compatibility.md` and `README.md` describe the CTR path as it was **before**
  `85f3c84` — they do not mention the counter base offset, and their "device" column
  still says ExeFS works on a device, which the real NSP disproved.
- Neither document records that the reported NSP failure was diagnosed and fixed, or
  that the fix is unverified.

## What has never been done, at all

- No stage has been run against a real game dump end to end. No dump and no
  `prod.keys` have been in this project's loop; the one real package the user tried
  failed at section 0.
- RomFS extraction has never run on a device.
- The game-data image has never been written on a device.
- `SwitchForge-machotest.ipa` has never been sideloaded, so the gate is untested.
- No IPA has been produced for a game, by any means.

## Rules for whoever continues

- Do not ask for, accept, log or upload a game dump or a key. Key **names** only;
  never values. The log already redacts; keep it that way.
- Do not claim a stage succeeded without its output. Report which of the six
  categories applies, and say plainly which ones do not.
- Correctness over speed. A wrong answer that looks finished costs more than a
  correct one that says it is unfinished.
- Do not modify ModShelf. It is a separate project in this workspace and is not part
  of this work.
- When a fix is made because something failed, say what the evidence was. The CTR
  bug was found by arithmetic on the report's own numbers, not by guessing.
