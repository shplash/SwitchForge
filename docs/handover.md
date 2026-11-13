# Handover

Written to be the first thing read by whoever picks this up next. It records where
the repository actually is — not where the roadmap would like it to be — what a real
device has proven and what it has not, and the order the work has to happen in.
Nothing here is a plan for later; everything is either a fact about the tree or an
instruction about the next action.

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
  (`https://github.com/shplash/SwitchForge`), branch `main`. The
  `flash/romfs-compatibility` and `flash/stages-7-10` branches are both merged into it.
- CI is green on `main` and was green on each branch before its merge.

**Real-device, real-dump evidence — app 0.1.0 build 70, iPhone16,1, iOS 27.0.1,
`The King is Watching [0100F2B023A26000][v0].nsp`, Program NCA at package offset
`0xB90`, master key revision 15, rights ID present.** Stages 1–5 all completed on
the phone against that one dump:

| Stage | What the device proved |
|---|---|
| Read the package | PFS0 parsed; four NCAs found; all four NCA headers decrypted |
| Check keys | the key the header named was present and opened the header |
| ExeFS (section 0) | ticket title key via `titlekek_15`, AES-CTR with the NCA-relative counter, master SHA-256 matched, **all 870 data blocks** matched, six files (57 MB) written, every one read back |
| RomFS (section 1) | `MaxLayers 7` accepted, **all six IVFC levels and 33,114 blocks verified**, metadata parsed, **37 files extracted**, every one read back |
| Game-data image | **541,403,418-byte `DMROMFS1`** written — 37 files, 42 index entries, 1,805-byte index — read back in 1 MiB pieces and every file's SHA-256 matched |

That is one title, one device. It says nothing about other titles, XCI, NSZ, an
update, or a second run. It is nevertheless real-dump and device evidence for the
whole extraction half of the pipeline, which is more than any earlier note in this
file claimed.

**What that evidence does not reach.** No nxnative host has mounted the image. The
format is checked against a transcription of the host's loader (see "The RomFS
image, and whether nxnative can mount it"), which is not the same as running that
loader — the C has never been compiled against a SwitchForge image. And nothing
after the image exists: no module rewriting, no shaders, no executable, no IPA for
a game.

**Do not revisit the CTR path or the IVFC layer count.** Both are device-proven
above; a failure in either on a new title is a new fact to investigate, not a
reason to change these rules.

## The next action, in order

The extraction half is done and device-proven. The next real work is packaging, in
this order:

1. **Make the image reachable by a host.** Write it where nxnative looks
   (`Documents/romfs.img`) and emit the `romfs.id` the host compares it against, from
   the identity line the image stage already computes. That is the difference between
   "the bytes are compatible" and "a host mounts it". See
   [romfs-image-compatibility.md](romfs-image-compatibility.md) § Incompatibilities.
2. **Compile the host's own loader against a real image.** `dm/host/romfs_image.h` is
   header-only C with no dependencies; a CI job can compile it and run
   `romfs_image_open` over an image this project writes. Until that exists, the
   compatibility claim rests on a transcription, not on the C.
3. **Then the rest of the pipeline**, in the order
   [roadmap.md](roadmap.md) gives: the vendored host, module rewriting, shaders, the
   executable, and packaging.

Do not reopen stage 4 to get there. If a later stage needs something from the RomFS
extraction that is not in the manifest, add it; do not re-derive the extraction.

## The IVFC layer count

The field at IVFC `+0x0C` is **`MaxLayers`**, a count of layers, and it is `7` for an
NCA RomFS: the master hash (kept in the header, at `0xC0`) plus the six hashed levels
(the six `0x18`-byte records at `0x10`). So seven does not mean seven records:

- switchbrew, NCA § IntegrityMetaInfo / InfoLevelHash: `MaxLayers` at `+0xC`, then
  `Levels` for `0x90` bytes (6 × `0x18`), then `SignatureSalt` at `0xA0`.
- hactool `ivfc.h`: `level_headers[IVFC_MAX_LEVEL]` with `IVFC_MAX_LEVEL = 6`, then
  `_0xA0[0x20]`, then `master_hash[0x20]`. `nca_process_ivfc_section` loops
  `IVFC_MAX_LEVEL` times and never reads the field. The RomFS is level
  `IVFC_MAX_LEVEL - 1`, i.e. index 5.
- hacPack `nca.c`: writes `ivfc_header.num_levels = 0x7` while filling
  `level_headers[0...5]` (block size `0x0E`, i.e. `0x4000`).

A seventh record would begin at `0xA0`, inside the salt, so the array stays six long.
`IVFC.parse` now accepts exactly 7, still refuses everything else (6 included, which
was the old wrong expectation), and keeps the master hash size, magic, block-size and
geometry checks. The `IVFC header` line in the diagnostics log records the id, the
master hash size, `MaxLayers` and all six records. Nothing about `IVFC.verify`
changed: the zero-padded final block, the level-by-level chain and the bounds checks
are as they were.

**Status:** in source, unit-tested (`IVFCHeaderTests`, `RomFSTests`),
reference-checked against the three sources above, and **device-proven and
real-dump-proven**: build 70 on the phone accepted `MaxLayers 7` for the real RomFS,
verified all six levels and 33,114 blocks, parsed the metadata and extracted 37
files. The correction is no longer a hypothesis about a value a device once
reported; it is the rule under which a real extraction completed.

## The RomFS image, and whether nxnative can mount it

The image stage is the one stage whose output can be compared with another project's
reader. It has been compared, guard by guard, and the comparison is tested; the
reader itself has not been run on it. Full report:
[romfs-image-compatibility.md](romfs-image-compatibility.md).

- **The bytes are compatible.** Every guard in nxnative's `romfs_image_open`
  (`dm/host/romfs_image.h`) is satisfied by what `GameDataArchive.write` produces:
  magic, the 32-byte header and its three little-endian `u64`s, 24-byte packed
  entries (`u64 a, b; u32 name; u16 nlen; u8 type, flags`), the name pool after the
  entries, the index last, breadth-first numbering with each directory's child run
  contiguous and sorted by name bytes, `a == next_child`, file ranges inside
  `[32, ioff)`, names under `0x300` bytes with no `/`, no NUL, not `.` or `..`, and
  `flags` zero. No format change was needed, so **the image build 70 produced
  satisfies every guard that loader states** — which is not the same as the loader
  having accepted it.
- **What is still missing is packaging, not bytes.** nxnative reads
  `Documents/romfs.img` and compares it against a `romfs.id` inside the app bundle
  (`dm/host/romfs_identity.h`, written by `romfs_image.py --identity` with `title=`,
  `version=`, `build=`). SwitchForge writes `GameData/RomFS.img` with `archive.json`
  beside it and keeps the identity line only inside that JSON. A vendored host would
  therefore answer `ROMFS_ID_MISSING` or `ROMFS_ID_NONE` — the wrong reason. Copying
  the image to `Documents/romfs.img` and emitting `romfs.id` is a packaging task.
- **Deliberate divergences**, none of which stops a mount: a damaged file
  (`IMG_ENT_DAMAGED`) is refused here because this writer only images verified bytes;
  an empty RomFS is refused rather than written as a root-only image; empty
  directories are dropped, because the tree is built from the extraction's file list.
- **A real risk**: two names differing only in case are legal in the format and
  written correctly from a manifest, but such a pair collides during *extraction* if the
  destination volume is case-insensitive. The extractor refuses the pair rather than
  losing one file, and the comment there records why. Upstream solves it with
  `.dm-case-N` host names and an xattr; there is no equivalent here yet.
- **The proof is a transcription, and only a transcription**,
  `App/Tests/HostImageCompatibilityTests.swift`: the host's checks re-implemented in
  Swift, sharing no code with this project's reader, run over the writer's output,
  plus sixteen mutations it must refuse. It compiles and passes in CI. **It is not
  the host's C loader.** Nothing has compiled `dm/host/romfs_image.h` against an
  image this project wrote, so the claim is "every guard the C states is satisfied
  by these bytes", not "the C accepted them". Compiling that header in CI is the
  step that would turn one into the other.

## The CTR fix, proven on one device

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

**Proven, not merely argued.** Build 69 on the phone ran this on the real NSP: the
master hash matched, all 870 ExeFS data blocks matched, and six files were written
and read back. The independent CTR tests added in `ec3c0bc` (against the NIST
vector, a transcription of `nca_update_ctr`, and ciphertext built with raw AES-ECB)
compile and pass in CI.

## Stopping a build, and what used to be wrong

A build's real work runs in `Task.detached`, so it does not run on the main actor. A
detached task **does not inherit its parent's cancellation**: `Task.isCancelled` inside
the extraction is always false, and `Task.cancel()` on the parent stops nothing.

What that meant in practice:

- `cancelBuild()` cancelled the task, set `runningTask` to `nil` and marked the build
  cancelled — all immediately. The detached extraction carried on reading the disc and
  writing files while the screen said the build had stopped.
- Because the reference was cleared at once, `isBuilding` went false and a **new build
  could start** while the old one was still writing into its own folder.
- An older build finishing later could then clear the **newer** build's `runningTask`,
  leaving the app thinking it was idle while that build was still running.

What it does now:

- `CancellationToken` (`App/Sources/Backend/CancellationToken.swift`) is an object the
  work itself asks — a lock-protected flag, safe to set on the main actor and poll from a
  background thread. It is passed into `BuildPipeline.Context` and down into both
  extractors, which check it before their first read and at each file.
- `cancelBuild()` sets the token and cancels the task, and **does not clear
  `runningTask`**. The build's own completion clears it, guarded by
  `activeJobID == jobID`, so a build can only ever clear its own reference.
- The stage loop stops between stages, and a stage that starts after a stop does not
  begin at all.
- A stopped extraction **publishes nothing**. ExeFS removes its staging folder; RomFS
  keeps its checkpoint so a later run can resume, and writes no manifest, so an
  incomplete folder can never be read as a finished one.
- The status and the closing log line are written by `finish`, the one place that knows
  the build has really ended.

**Evidence:** in source, unit-tested (`CancellationTokenTests`, `PipelineRunnerTests`,
`ExeFSExtractorTests`, `RomFSExtractorTests`), CI-tested. **Not device-tested**: nobody
has pressed Stop on a phone and watched the work stop.

## What the tests cover now, and what they still do not

Before this, nothing tested the stage loop, package selection, the ticket table or
cancellation: the only way to exercise them was a real build on a device. That is how a
selection bug and a cancellation bug both reached a phone.

| Area | Test file | Kind |
|---|---|---|
| Which Program NCA is chosen, and the message for each refusal | `ProgramSelectionTests` | pure logic, no files |
| Stage order, stop rule, cancellation checkpoints | `PipelineRunnerTests` | pure logic, no files |
| The cancellation signal itself | `CancellationTokenTests` | pure logic, with a concurrency test |
| Ticket signature lengths and data offsets, all seven types | `TicketSignatureTests` | synthetic tickets |
| A stopped extraction publishes nothing | `ExeFSExtractorTests`, `RomFSExtractorTests` | synthetic package |

To make the loop testable without a mock architecture, the loop itself moved out of
`AppModel.execute` into `PipelineRunner.run`, which takes the stage bodies as a closure.
The app passes `BuildPipeline.run`; the tests pass closures that record what happened.
**The same loop runs in both.** No stage body was changed for the tests.

Still untested, and not claimed: `AppModel`'s own state machine, `PackageInspector`,
`KeyFileInspector` and `MetalCompiler`. `AppModel` is `@MainActor` and entangled with
SwiftUI, `Storage` and the diagnostics writer; testing it would mean standing up the
whole app, which the project's test bundle deliberately does not do.

## A ticket's signature table, corrected

`NCADecryptor`'s table of ticket signature lengths was **wrong for five of the seven
signature types**: `0x010001`/`0x010004` were `0x200` instead of `0x100`,
`0x010002`/`0x010005` were `0x100` instead of `0x3C`, `0x010003` was `0x100` instead of
`0x200`, and `0x010006` was `0x3C` instead of `0x14`.

It went unnoticed because the table never decided anything: the lookup tries several
offsets and lets a 128-bit rights-ID match decide, so a wrong entry cost a wasted read
and the right one was still in the fallback list. That is exactly why it should not be
left wrong — it would fail outright if the fallback ever lost the right value, and it is
the kind of error that makes the next reader distrust the whole file.

The table now matches switchbrew's Ticket page exactly, including the two ECDSA types'
extra `0x40` of padding, which puts their data at `0x80` rather than the `0x40` an
"align only" rule would give. `ticketSignatureLength` and `ticketDataOffset` are internal
so the tests can assert every type; the fallback list is kept, so a ticket whose type
field this project has never seen is still found by its rights ID. Title-key derivation
is untouched.

**Evidence:** in source, unit-tested (`TicketSignatureTests`), reference-checked against
switchbrew. The Core Keeper run parsed its tickets under the old table, so this change
does not alter any result already reported.

## Two findings that did not hold up

Recorded because they were asserted and then checked:

- **`PackageScanner.swift:122` was reported as a force-unwrap crash. It is guarded.**
  `ncas` is `members.filter { $0.header != nil }`, so the `header!` in `summary` cannot be
  nil. No change was made.
- **Case-only filename collisions were said to break extraction on iOS.** Overstated: a
  RomFS is case-sensitive, and whether the destination volume is case-insensitive depends
  on how it was formatted — APFS can be either. The refusal in `RomFSExtractor` is kept
  because writing both names would silently lose one file on a case-insensitive volume,
  and the API this project uses cannot reliably decide which kind of volume it has. Only
  the comment was wrong; it now says this is a deliberate, conservative choice and records
  that a game holding such a pair cannot be extracted yet.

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

Six kinds of evidence, never merged into one "working": **in source** (code exists),
**unit-tested** (a test here passes on synthetic fixtures), **CI-tested** (Actions compiles
and runs it), **device-tested** (ran on a phone, with a log), **dump-tested** (ran on a real
game's own files). A stage can be all of the first three and still useless.

| Stage | Evidence | Notes |
|---|---|---|
| Read package headers (NSP, XCI, NSZ, XCZ, NUP) | in source, unit-tested, CI-tested, **dump-tested** | one title, one device |
| Summarise `prod.keys`, check keys against a package | in source, unit-tested, CI-tested, **dump-tested** | names only, never values |
| Choose the base-game Program NCA | in source, unit-tested, CI-tested | `ProgramSelector`; **not yet run on a dump** — the Core Keeper re-run is the test |
| Decrypt ExeFS (Program NCA section 0) | in source, unit-tested, CI-tested, **device- and dump-tested** | build 70: 870 blocks, six files, all read back |
| Decrypt RomFS (Program NCA section 1) | in source, unit-tested, CI-tested, **device- and dump-tested** | build 70: six IVFC levels, 33,114 blocks, 37 files, all read back |
| Write the game-data image (`DMROMFS1`) | in source, unit-tested, CI-tested, **device- and dump-run** | build 70: 541,403,418 bytes, 42 entries, read back. Host mounting still unproven |
| Read a game-data image at run time | in source, unit-tested, CI-tested (the reader only) | the host's filesystem layer is missing |
| Mount the image in a host | not built | no host vendored. `romfs.id` can now be written (`RomFSIdentity`) and the host's real paths are named (`HostBundle`), but **nothing yet moves the image to `Documents/romfs.img`** — see [stages-7-10.md](stages-7-10.md) §6.1 |
| Merge a game update (BKTR) | not built | must be a virtual filesystem over two sections, not a rewrite. **Core Keeper's update NSP was read, not merged**, and its RomFS failure is diagnosed as update selection — see "What the real builds proved" |
| Read an XCI game card image | not built | |
| Rewrite modules (stage 6) | another agent's; not touched here | |
| **Split** shaders out of the binaries (7a) | **not built** | upstream's per-engine scanners, 3,540 lines |
| **Read** a split package (7b) | in source, unit-tested, CI-tested | `ShaderPackage`. A parser, not a splitter |
| **Translate** NVN to Metal (7c) | **not built**; routes analysed | the sources are in hand and the block is stage 7a, not iOS — [stages-7-10.md](stages-7-10.md) §3.4 |
| Pack a shader library `b-<V>.img` | in source, unit-tested, CI-tested | `ShaderLibrary`; `V` is `dmsh_chain.py`'s, not this project's |
| Compile MSL on device | in source, **device-run** | `MTLDevice.makeLibrary(source:)`, self-test program only |
| Parse and validate a Mach-O | in source, unit-tested, CI-tested | |
| Append a segment, rewrite load commands | in source, unit-tested, CI-tested, **proven on a real executable in CI** | `otool` and `codesign` both accept the result |
| `getsectiondata` finds an appended section | built, packaged as a second IPA | **never sideloaded** — this is the gate |
| Generate the app executable | designed, not built | |
| Write `romfs.id` for the host | in source, unit-tested, CI-tested | the identity `romfs_id_same` compares, hashed as `romfs_identity.h` does |
| Package the IPA | in source, unit-tested, CI-tested | `Payload/<App>.app`, read back and checked; the game's data refused. **Never packaged a converted game**; signing is the sideloader's step |

### What the real builds proved, and what they did not

**Build 70, on *The King is Watching* `[0100F2B023A26000][v0].nsp`** — device and dump:
NCA decryption; ExeFS extraction (870 data blocks, six files, all read back); the IVFC
header's `MaxLayers` read as 7 (the master hash plus six hashed levels); all six levels
and 33,114 blocks verified; 37 RomFS files extracted and read back; a 541,403,418-byte
`DMROMFS1` image written, read back and verified. This is the evidence behind the
`dump-tested` marks above.

**Core Keeper, two NSPs (base game and update)** — dump, and a failure worth stating
exactly. Both package headers parsed; eight NCA headers decrypted; **ExeFS extraction
succeeded with 1,271 verified data blocks**; **RomFS extraction failed** because neither
attempted title-key derivation reproduced the IVFC master hash.

**The cause, as far as it has been established.** A folder holding a base game and its
update holds two Program NCAs. The extract stage used to walk the folder in file-name
order and take the first container holding *any* Program NCA, so an update's package —
which sorts beside the base game's and carries a Program NCA of its own — could be the
one chosen. An update's RomFS is a **patch (BKTR) section**, a description of differences
from the base game rather than a filesystem, so reading it as one fails its integrity
check for a reason that has nothing to do with the key. That is a plausible explanation
for ExeFS succeeding while RomFS failed in the same run.

**What is confirmed and what is not.** Confirmed from the source: the selection was made
by file-name order and by nothing else, and no stage distinguished a base game from an
update. Not confirmed: that *this* run picked the update. The dump has **not been re-run**
against the fix, so the Core Keeper failure is **diagnosed, not resolved**. Re-running it
is the test that would settle it.

**What changed.** Selection is now made from the parsed headers alone
(`App/Sources/Backend/Package/ProgramTitle.swift`): the low 13 bits of a Program ID say
base game (`0x000`), update (`0x800`) or add-on content (`0x1000 + n`), every container's
Program NCAs are gathered before anything is decided, and the order is fixed so two runs
agree. An update-only folder is reported as update-only, two different base games are
refused rather than guessed between, and no path silently falls back to "the first one
found". **Merging an update over the base game is not implemented**; an update-only
folder says so.

**BKTR detection is not implemented, deliberately.** The NCA FS header carries no marker
saying a RomFS section is a patch section: BKTR is a *filesystem type* inside the RomFS
data, which would have to be read and decrypted before it could be recognised. Rather
than guess at a field, update NCAs are prevented from being selected at all. A distinct
"this is a BKTR patch" outcome would need the section decrypted first, and is the next
step after the base-game path is proven on a dump.

That failure is an unresolved **multi-package selection** problem. It is not evidence
that the base game's ExeFS extraction is broken — that succeeded in the same run — and it
is not evidence that update merging works. The update was detected and its headers read;
nothing was merged.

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

### The order rule that nothing checked, and the device found

`codesign` accepted the layout above, and dyld still refused it on the phone with
`segment '__LINKEDIT' file offset out of order`. Both are true at once because they
check different things, and this project checked only the first.

`dyld3::UnsafeHeader::validSemanticsSegments` (Apple's `dyld`, `mach_o/UnsafeHeader.cpp`)
walks the `LC_SEGMENT_64` commands **in load-command order** and compares each with the
one before it:

    if ( (b.file.start < a.file.start) && (b.file.start != b.file.end) )
        return Error("segment '%s' file offset out of order", a.name.c_str());
    if ( b.vm.start < a.vm.start ) return Error("segment '%s' vm address out of order", ...);

Note which segment it names: the **earlier** one. So the message named `__LINKEDIT`
while the segment actually in the wrong place was the one listed after it. The writer
put the new content in a gap before `__LINKEDIT` — right, because the signer extends
`__LINKEDIT` to the end of the file — and then appended the new segment commands at the
end of the list. In load-command order that reads as `__LINKEDIT` at the higher file
offset, followed by segments at lower ones. Their ranges do not overlap, so an overlap
check passes them; a gap between ranges is legal, being out of order is not.

The CI numbers that show it, from the build the user installed:

| Segment | Listed | File range | Memory range |
|---|---|---|---|
| `__DATA` | 4th | 966656 + 16384 | 0x1000ec000 |
| `__LINKEDIT` | 5th | 1032192 + 1161912 | 0x1000f8000 |
| `__DMPOCT` | 6th | **983040** + 32768 | 0x100314000 |
| `__DMPOCW` | 7th | **1015808** + 16384 | 0x10031c000 |

Both appended offsets are below `__LINKEDIT`'s while being listed after it, which is
the refusal exactly.

**The fix** is in `MachOWriter`: the new segments' commands are written **before**
`__LINKEDIT`'s, and `__LINKEDIT`'s `vmaddr` moves up with its bytes. Moving only the
file offset would have traded this refusal for the address one, because dyld applies
both comparisons in the same loop. `MachO.validate` now enforces both orders too, so the
independent parser refuses what dyld refuses instead of accepting it — which is why the
writer can no longer produce this shape, and why the existing unit tests would catch a
regression. CI additionally reads the **signed** artifact's `otool -l` output with
`awk` and refuses a build whose segment order is not ascending, so the check does not
rest on this project's own code.

**Evidence level:** in source, unit-tested, reference-checked against Apple's dyld
source. **Not device-tested**: no build carrying this fix has been sideloaded.

### The signer's refusal: two explanations disproved

Keeping `__LINKEDIT` last in the file made `codesign` happy. The ordering fix made dyld
happy. `codesign --verify --deep --strict` then refused the rewritten bundle, and **two
explanations for that have now been disproved by measurement**:

| Layout | dyld | `codesign --strict` |
|---|---|---|
| appended after `__LINKEDIT`, 1 MiB VM gap | refused: file offset out of order | passed |
| commands listed before it, 1 MiB VM gap | accepted | **refused** |
| commands listed before it, no VM gap at all | accepted | **refused** |

The third run has every virtual range contiguous — `__TEXT`, `__DATA_CONST`, `__DATA`,
the appended segments and `__LINKEDIT`, no gaps — which disproves the idea that packed
ranges are what the signer wants. **A gap between segments is not the cause.**

**What is established:** the load commands must list the segments in the same order as
their file offsets and their addresses. That fix works, and it is enforced in
`MachO.validate` and checked on the signed artifact in CI.

**What is not:** why the signer rejects the rewritten executable. The candidates are the
appended segments lying outside what the linker laid out, their protections or flags, or
the ad-hoc signature over rewritten pages itself. None is proven, and the writer no
longer claims one. The packaging step prints the plain and strict verifications
separately, every segment field, the signature's `codeLimit` and the identity, so the
next attempt starts from a measurement.

**Consequence for the device test:** a `machotest` IPA cannot be produced while strict
validation fails, because the packaging step refuses to publish one it cannot verify. The
gate is therefore blocked on the signer, not on the phone, and no build is ready for the
user to sideload.

What is not proven: that iOS loads such an executable and that
`getsectiondata("__DMPOCT", "__dmpocx0")` returns those bytes on the device.
`SwitchForge-machotest.ipa` exists for exactly that run, and Settings › Executable
performs the check.

**It has now been sideloaded once, and dyld refused it.** The build the user installed
in LiveContainer failed before the check could run:

    dlopen(.../SwitchForge, 0x0109):
    tried: '.../SwitchForge' (segment '__LINKEDIT' file offset out of order)

So the gate is **closed, and it failed for a reason nobody here had checked for**. The
cause, the fix and the evidence are in "The gate, and why nothing else matters first"
below. Until a build carrying that fix is sideloaded and reports the marker, the gate
stays closed.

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
- **The game-data image is upstream's `DMROMFS1` layout**, so that a vendored host
  can read it unchanged: 32-byte header, file bytes, then 24-byte index entries and a
  name pool, index written last so a truncated copy is refused rather than mounted.
  Every guard the host's loader states is satisfied by the bytes (transcribed and
  tested); the loader itself has not been run against one.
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
- **A passing signature check says nothing about whether the image loads.** `codesign`
  and dyld check different things. A build that `codesign --verify --deep --strict`
  accepted was refused on a phone at `dlopen` with `segment '__LINKEDIT' file offset out
  of order`, because dyld also requires the load commands to list the segments in
  ascending file-offset and address order. Before trusting a rewritten executable,
  check that rule — `MachO.validate` now does, and the packaging step checks the signed
  artifact's `otool -l` output independently.
- **When a shared format is involved, read the consumer's source for its error
  strings.** The `__LINKEDIT` refusal was diagnosed in minutes by finding the message in
  dyld's `mach_o/UnsafeHeader.cpp` and reading the condition — including the fact that it
  names the *earlier* segment, which is what pointed at the real mistake.
- **The CI concurrency group can be held by an orphaned run** that no runner will
  ever receive a cancel for, and every later push then queues behind it without
  registering a check. The escape hatch is bumping the group suffix in
  `build.yml`; it is at `switchforge-ipa-v6` (bumped twice now, for this reason).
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
  `IVFC`, `RomFS`, `ExeFSExtractor`, `RomFSExtractor`, `ProgramTitle` (which Program NCA
  a build may use, and the message for each refusal).
- `App/Sources/Backend/CancellationToken.swift` — the stop signal the detached work
  actually asks.
- `App/Sources/Backend/PipelineRunner.swift` — the stage loop: order, the stop rule and
  the cancellation checkpoints, with the stage bodies passed in.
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

## Statements in this file that are now superseded

This file has carried several claims that later evidence disproved. They are listed
here rather than deleted, so nobody re-derives them from a fragment:

- **"No stage has been run against a real game dump."** Superseded: build 70 ran
  stages 1–5 against one real NSP on one device (see the table above).
- **"RomFS extraction has never run on a device."** Superseded: six IVFC levels,
  33,114 blocks, 37 files, all read back.
- **"The game-data image has never been written on a device."** Superseded: a
  541,403,418-byte image was written and read back.
- **"The IVFC layer-count change has unit tests and reference checks only."**
  Superseded: it is the rule the real extraction completed under.
- **"The CTR fix is unverified."** Superseded: proven on the device at build 69.
- **"No IPA exists for the IVFC fix."** Superseded: build 70 was sideloaded and run.
- **"Core Keeper's RomFS failure is a key-selection problem."** Narrowed: it is a
  **package**-selection problem — the extract stage could choose the update's Program NCA
  — and it is diagnosed from the source, not re-run. See "What the real builds proved".
- **"Cancelling a build stops it."** Superseded: it did not reach the detached work. See
  "Stopping a build, and what used to be wrong".
- **"`PackageScanner.swift:122` can crash on a force-unwrap."** Incorrect: `ncas` is
  filtered to entries whose header decrypted, so it cannot be nil there.
- **"`codesign --verify --deep --strict` accepting the rewrite means it will load."**
  Disproved on a phone: the same build signed and verified in CI, and dyld refused it
  with `segment '__LINKEDIT' file offset out of order`. The signer and dyld check
  different things. See "The order rule that nothing checked".

What has *not* been superseded, and must not be read as if it had: no host has
mounted the image, `getsectiondata` has never been exercised on a device, no game
has been converted to an IPA by any means, and none of the stages after the image
exists at all.

## What has never been done, at all

- **A host mounting the image.** No nxnative host has read a SwitchForge image, and
  the host's own C loader has never been compiled against one.
- **`getsectiondata` on a device.** `SwitchForge-machotest.ipa` has been sideloaded
  once, and dyld refused the executable before the check could run; the fix for that
  refusal has not been through a device. The executable gate is still untested.
- **Any stage after the image.** No module rewriting, no shader extraction or
  translation, no game executable, no IPA for a game.
- **A re-run of Core Keeper against the selection fix.** The cause is diagnosed from the
  source; the dump has not been put through the fixed build.
- **Any title other than *The King is Watching*, and no update, DLC, XCI, NSZ or
  XCZ.** One dump, one device, one run.

## The iPhone test the executable gate needs

The gate is one question: will iOS load an app whose executable was extended after
signing, and will `getsectiondata("__DMPOCT", "__dmpocx0")` return the bytes written
there? CI proves the file is structurally valid — `otool` reads it and
`codesign --verify --deep --strict` accepts it — but that is **not** enough: a build
that satisfied both was still refused by dyld on the phone. Only a device proves it
loads.

Everything needed is built by CI, so no Mac is involved:

1. **The artifact.** On the `builds` draft release, the asset named
   `SwitchForge-machotest-<version>-<build>.ipa`. Not the main app IPA: that one has no
   appended segment. The machotest build's bundle id is
   `com.shplash.switchforge.machotest`, so it installs beside the normal app.
2. **Sideload it** with SideStore, AltStore or LiveContainer, as usual. Turn on
   **Increased Memory Limit** if the sideloader offers it.
3. **Where to look.** Open the app, go to **Settings**, find the **Executable** section,
   and tap **Check the executable's sections**. That runs the check and reports what it
   found.
4. **What proves success.** The report says the section `__DMPOCT,__dmpocx0` is present
   and that `getsectiondata` returned bytes matching `53 57 46 4F 52 47 45` ("SWFORGE"),
   in the file and in the loaded image. That is the gate open.
5. **If it fails,** the screen says which part failed. Share the diagnostics report from
   that screen — it records the Mach-O header fields the lookup used and the error, and
   contains no key material and no game data.

**What it means either way.** Success proves an app can carry its own appended code, so
the product is possible. Failure is equally useful: it says the game's code has to live
in a reserved region inside `__TEXT` at template-build time instead, which changes the
template and nothing else in the pipeline.

**Status: run once, and it failed before the check.** The first sideload died at
`dlopen` with `segment '__LINKEDIT' file offset out of order`, which is dyld refusing the
segment order — see "The order rule that nothing checked". The writer is fixed and the
validator now enforces the rule, but **no build carrying that fix has been tried**. If a
new build reports the same message, the fix did not work and the next step is the
reserved-region template; if it launches and reports the marker, the gate is open. Until
someone reports back, the gate is closed and nothing in this file should be read as
saying otherwise.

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
