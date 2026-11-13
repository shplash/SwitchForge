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
  `flash/romfs-compatibility` branch (the image compatibility audit) is merged into
  it.
- CI is green on `main` and was green on the branch before the merge.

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
  written correctly from a manifest, but the writer reads its bytes from a
  case-insensitive volume, so such a pair collides during *extraction*. It fails
  loudly rather than producing a wrong image. Upstream solves it with `.dm-case-N`
  host names and an xattr; there is no equivalent here yet.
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
| Decrypt ExeFS (Program NCA section 0) | in source, unit-tested, CI-tested, **device- and dump-tested** | build 70: 870 blocks, six files, all read back |
| Decrypt RomFS (Program NCA section 1) | in source, unit-tested, CI-tested, **device- and dump-tested** | build 70: six IVFC levels, 33,114 blocks, 37 files, all read back |
| Write the game-data image (`DMROMFS1`) | in source, unit-tested, CI-tested, **device- and dump-run** | build 70: 541,403,418 bytes, 42 entries, read back. Host mounting still unproven |
| Read a game-data image at run time | in source, unit-tested, CI-tested (the reader only) | the host's filesystem layer is missing |
| Mount the image in a host | not built | no host vendored. `romfs.id` can now be written (`RomFSIdentity`) and the host's real paths are named (`HostBundle`), but **nothing yet moves the image to `Documents/romfs.img`** — see [stages-7-10.md](stages-7-10.md) §6.1 |
| Merge a game update (BKTR) | not built | must be a virtual filesystem over two sections, not a rewrite. **Core Keeper's update NSP was read, not merged** — its RomFS extraction failed on key selection |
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

That failure is an unresolved **multi-package key-selection** problem. It is not evidence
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

What has *not* been superseded, and must not be read as if it had: no host has
mounted the image, `getsectiondata` has never been exercised on a device, no game
has been converted to an IPA by any means, and none of the stages after the image
exists at all.

## What has never been done, at all

- **A host mounting the image.** No nxnative host has read a SwitchForge image, and
  the host's own C loader has never been compiled against one.
- **`getsectiondata` on a device.** `SwitchForge-machotest.ipa` has never been
  sideloaded, so the executable gate is untested.
- **Any stage after the image.** No module rewriting, no shader extraction or
  translation, no game executable, no IPA for a game.
- **Any title other than *The King is Watching*, and no update, DLC, XCI, NSZ or
  XCZ.** One dump, one device, one run.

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
