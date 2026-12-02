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
  (`https://github.com/shplash/SwitchForge`), branch `main`, working tree clean.
  `flash/romfs-compatibility`, `flash/stages-7-10` and `fix/audit-confirmed-defects`
  are all merged into it. `fix/macho-segment-order` (PR #3) was **closed, not merged**:
  its documentation claimed a `codesign` result that two CI runs had already measured
  false. The two pieces of it worth keeping — `MachO.checkSegmentOrder` and the
  ordering of `__LINKEDIT`'s command in `MachOWriter.append` — were ported into `main`
  before it was closed.
- **CI is red on `main`, and the failure has not been read.** On `b7513cc` ("Pass the
  refusal as detail, not as an error") the `Source checks` job passed in 3s, and the
  `Build and package the IPA` job ran 14m 27s before the step `Run the unit tests`
  exited 65. The app target **compiled**, including stages 7, 9 and 10 — the first time
  those were ever compiled — and then a test failed. **Nobody has opened that log.** It
  is the first task, before any new work: `github_checks` with `action: "logs"`,
  `job_id: 133683891933`.
- The green run this follows was job `133659806848` on `2ee20af`: `Source checks` 4s,
  `Build and package the IPA` 6m 11s, every unit test ran, the Mach-O experiment passed,
  both IPAs packaged and attached. Two commits landed after it, and both touch the
  packaging half, so `2ee20af` is not evidence about what is on `main` now.
- An earlier failure, worth remembering because the compiler named it exactly: a local
  `var stage: Stage?` shadowed the static `stage(control:code:)` function, so two call
  sites in the same block resolved to the variable.
- The workflow is two jobs now: `sources` on `ubuntu-latest`, then `build` with
  `needs: sources`, so a source-check failure costs seconds instead of a Mac queue.
- **The runner is `macos-15-intel`, deliberately.** `macos-15` is the arm64 label and that
  pool is capacity constrained: five runs in a row were cancelled before a single step ran,
  with "the job was not acquired by Runner of type hosted". The Intel pool is separate, and
  the `iphoneos` output is identical.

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
loader — the C has never been compiled against a SwitchForge image. And nothing after
the image is proven: module rewriting is in source but unverified, the stages that build
an executable and package an IPA are written and compile in CI but have never been run,
no shader has ever been split on a dump, and none has been translated.

**Do not revisit the CTR path or the IVFC layer count.** Both are device-proven
above; a failure in either on a new title is a new fact to investigate, not a
reason to change these rules.

## The embedded-module branch

The work to load a game's own modules from the signed executable lives on
`runtime/embedded-modules`, not `main`. It is pushed and tracks its own CI: the
module-index and NSO-rewriter workflows run on every push to it.

- The architecture is [DMMODIDX v3](../handover/DMMODIDX-v3-revised-design.md): the
  signed index supplies metadata and packed piece ranges to the vendored
  `Host/host/loader.c`, rather than reimplementing its mapping, symbol or relocation
  work. The rejected first design and its review are beside it.
- The index codec is in source and verified in CI:
  `App/Sources/Backend/Modules/ModuleIndexV3.h/.c` reads and validates the 64-byte
  header, 144-byte module records and packed 40-byte piece records;
  `ModuleIndexV3Write.h/.c` writes the same layout and checks its output with the
  reader; `Scripts/module-index-v3-check/main.c` covers trailing, front and back
  patches, capacity boundaries and malformed records, and
  `Scripts/check-module-index.sh` compiles and runs it.
- The gate table is in source: `ModuleGateTable.h/.c` writes and validates the 64-byte
  `DMMGTAB0` header and 32-byte records, with the 8,192 cap and the three kinds the
  app's rewriter emits.
- The loader's index source is in source: `Host/host/module_source.h/.c` reads
  `__TEXT,__dmcode` and `__TEXT,__dmmeta` and hands `loader.c` one record per module;
  `loader.c` fills each `module_t` from it, maps the packed pieces through the
  existing `remap_at` / `jit_slot` path, and registers the gate records through the
  unchanged `gate_register` after checking each branch reaches its stub. `main.c`
  takes the module list from the index. `Scripts/module-source-check` exercises the
  adapter and the gate table, and `Scripts/check-nso-rewriter.sh` links the same
  sources into the signed arm64 fixture.
- Not implemented: the producer that writes the index and gate section, the
  `__TEXT,__dmmeta` link-time reservation, the `HostRuntime.prepare` gate, RELR
  pre-validation, the below-SP spill fix in `NxNativeStubs`, a fixture that maps the
  index's pieces end to end, and the device `getsectiondata` test. **Indexed Play is
  still blocked.**
- The current checkpoint and next actions are in
  [handover/ACTIVE.md](../handover/ACTIVE.md); the detailed design is in
  [handover/DMMODIDX-v3-revised-design.md](../handover/DMMODIDX-v3-revised-design.md).

## The next action, in order

The extraction half is done and device-proven. The packaging half is written and
compiles, and nobody has ever run it on a phone. In this order:

1. **Read the failing CI log and fix that cause, and nothing else.** `main` is red at
   `b7513cc`, job `133683891933`, step `Run the unit tests`, exit 65. The test names
   itself in the log. Commit the fix with a title only and push; let the run decide
   whether it worked.
2. **When `main` is green, run the executable gate on a phone.**
   `SwitchForge-machotest-<version>-<build>.ipa` is built and attached to the draft
   `builds` release; sideloading it and tapping Settings › Executable › Check the
   executable's sections is the one question nothing else can answer. See "The iPhone
   test the executable gate needs".
3. **Then run a build on a phone, on Balatro** — the dump the last diagnostics report
   came from. The pipeline now runs to the end and writes an IPA. What to expect:
   stage 7 **`.skipped`**, because Balatro is a LÖVE/Lua game and its RomFS is 200
   `.lua` files with no shader container, so zero shaders is the right answer and not a
   fault; stage 8's self-test `.done`; stage 9 **`.done` on an ordinary install**, or
   **`.skipped` with the remedy named** when the app was installed by a tool that runs it
   as a library (build 145: `MH_DYLIB`, which is why that run stopped there); stage 10
   `.done` either way. Anything reported `.failed` or `.blocked` is the new evidence, and
   the diagnostics report from that screen is what to share.
4. **Make the image reachable by a host.** `packageStage` now writes a real `romfs.id`
   into the packaged app, but the image itself still goes to `GameData/RomFS.img`, not
   to `Documents/romfs.img` where nxnative looks. Moving it is a small, separate task.
   See [romfs-image-compatibility.md](romfs-image-compatibility.md) § Incompatibilities.
5. **Compile the host's own loader against a real image.** `dm/host/romfs_image.h` is
   header-only C with no dependencies; a CI job can compile it and run
   `romfs_image_open` over an image this project writes. Until that exists, the
   compatibility claim rests on a transcription, not on the C.
6. **Vendor the host.** `App/Sources/Backend/Host/` holds only `RomFSIdentity.swift`.
   The ~36,000-line `dm/host` tree in `_research-nxnative` (157 files: `loader.c`,
   `hle_svc.c`, `hle_hid.c`, `hle_thread.c`, `hle_fs.c`, `front_mac.m`,
   `romfs_image.h`) is what stands in for Horizon. Until it is vendored, no IPA this
   project produces will run a game.
7. **Then the rest of the pipeline**, in the order
   [roadmap.md](roadmap.md) gives: shaders, and a game that runs.

Do not reopen stage 4 to get there. If a later stage needs something from the RomFS
extraction that is not in the manifest, add it; do not re-derive the extraction.

## What changed in this session, and the decision it rests on

### Build 145: stage 9 failed because the app's own binary is a dylib

The diagnostics report from build 145 on Balatro, on a phone, ended at stage 9 of 10:

    The app's own executable could not be parsed: This Mach-O has file type 6, not MH_EXECUTE.

File type 6 is `MH_DYLIB`. `Bundle.main.executableURL` pointed at a dylib, which is not what
an ordinary iOS install has — it is what a sideloader that runs the app **as a library**
leaves. LiveContainer and the other dylib-converting tools take an app apart and load its
main binary into their own process, and the container path in that report
(`…/Documents/Data/Application/<uuid>/Documents/…`, one Documents inside another) is that
kind of launch. So this was not a fault in the game, in the parse or in the writer: the
install had no `MH_EXECUTE` for the game's code to be written into.

Two things were wrong with how the app responded, and both are fixed.

1. **A template problem stopped the whole run.** `linkStage` returned `.failed`, and
   `AppModel`'s `stopsTheRun` ends the run on `.failed`, so stage 10 never executed and the
   build produced no IPA at all — for a reason about the install rather than the game. It is
   now `.skipped`, with a note that says the install is the cause and what to do about it.
   The same was done for a template the parser cannot read, an executable with no
   `__TEXT,__dmcode`, and a rewrite whose fixups do not describe a placeable layout. The one
   refusal that stays `.failed` is `MachOWriter.write` refusing a payload the stage's own
   size guard already passed: that is a fault in this project, not in the file, and it also
   now removes the half-written executable so the package stage cannot ship it.

2. **The bundle was assumed rather than asked.** `locateTemplate()` now reads the header of
   the file the bundle names, and when that is not `MH_EXECUTE` it searches the bundle — one
   level deep, at most 64 files, one 32-byte read each — for any file that is. An installer
   that converts the main binary may leave the original beside it.

**The recovery, and what it rests on.** When no `MH_EXECUTE` turns up anywhere, the file the
bundle names is offered back as a program **if and only if** three things hold, in this
order: its header says `MH_DYLIB`; it holds `LC_MAIN`, which a linker writes for a program
and never for a library; and the result parses and validates as an `MH_EXECUTE` carrying
`__TEXT,__dmcode`. Then the four bytes of the header's `filetype` field are written as
`MH_EXECUTE` and **no other byte changes** — there is a test that compares every byte past
the header to prove it. A real library fails the `LC_MAIN` test, and `MachOSelfTest` and the
stage note both say the recovered route has never been launched. If the packaged app with
the corrected header does not open, that header field is the thing to look at.

`packageStage` uses the corrected bytes when it has them, writing them beside the IPA output
rather than over the running app's own binary, and its note stops claiming the result
"installs and launches" when the source was a relabelled copy.

**The package stage's fallback is the app's own binary and nothing else.** It used to take
whatever `locateTemplate()` returned, which after the search above could be a framework's or
a helper's `MH_EXECUTE` — packaging that as the app's main binary would produce an archive
worse than the app it came from. It now always names `Bundle.main.executableURL`, and uses
the recovery only to correct *that* file's header. The two stages therefore agree on what
"the app's executable" means.

**What this means for the next phone run.** On an ordinary install, none of this executes:
the template is the app's own `MH_EXECUTE` and stage 9 proceeds exactly as before. On a
dylib-converting install, stage 9 either finds a real executable in the bundle or reports
`.skipped` with the remedy, and stage 10 still produces an IPA — one that says it does not
carry the game's code. Both outcomes are honest; neither stops the pipeline.

The remaining fault after that is unchanged and is **not** this one: `App/Sources/Backend/Host/`
holds only `RomFSIdentity.swift`, so a produced IPA has no host to run the game.

### The earlier changes this session made

Written 2026-11-16, against `b7513cc`. Five changes landed in the packaging half, and
each one is a fact someone would otherwise have to rediscover from the diff.

- **Stage 7 no longer returns `.blocked`, and that was the fault that stopped every
  build.** `AppModel` ends the whole run on `.blocked`, so while the shader stage
  blocked, stages 8, 9 and 10 never executed and **no game could ever produce an IPA**.
  `BuildPipeline.splitStage` now returns `.done` when it wrote and verified its packages,
  `.skipped` when it has nothing to package, and its note states plainly that the
  shaders are **not translated**. The same reasoning was applied to stage 9 — `.skipped`,
  not `.blocked`, when there is no rewritten module or the payload does not fit the
  reservation — and to stage 10, which packages the app's own executable when no linked
  one exists and says in its note that the app does not carry the game's code. The
  consequence to hold onto: **a build now finishes, and the IPA it writes does not run
  the game.** Both halves of that sentence matter.
- **The shader scan opens engine archives.** `App/Sources/Backend/Shaders/EngineArchive.swift`
  reads a Unity bundle (`UnityFS`/`UnityWeb`/`UnityRaw`, blocks stored or LZ4, with a
  hand-written block decoder) and an uncompressed Unreal pak, and `ShaderSplitter.scan`
  recurses into their entries to a depth of 3. A CRI CPK and a Capcom PAK are
  **recognised and named rather than parsed**, and a compressed pak entry is refused by
  name, so a game whose shaders are inside one of those says so instead of reporting "no
  shaders".
- **The reservation is 32 MiB, up from 1 MiB.** One constant,
  `SwitchForgeCodeReserve` in `App/Sources/Backend/MachO/ExecutableReservation.c`. The
  measurement behind it is on the device at build 130: Balatro's rewritten modules are
  `main` 5.4 MB, `rtld` 65 KB and `sdk` 14.7 MB — about 20 MB together. It costs 32 MB
  of zeros in `__TEXT` of every build, which is why the file records it as a
  build-time parameter rather than a design.
- **A module's bss is no longer carried as file bytes.**
  `EmbedPlanner.plans(for:)` empties the middle piece (`__img`, covering bss + key page
  + patch area) when every byte of it is zero, so the section is still declared and
  carries no file bytes, and `linkStage` trims trailing zeros from the payload before
  writing — the reservation is already zero-filled. Carrying the bss made that 20 MB
  payload 283 MB.
- **`Scripts/check-sources.sh` now refuses the block instead of requiring it.** It used
  to fail unless `splitStage` contained `.blocked(`; it fails now if anybody puts one
  back. It also checks the "These are not translated" sentence, that every package is
  written and read back, and that the engine-archive reader is on the source list.

One inconsistency is left deliberately, because it is a comment and this session was for
notes rather than code: the doc comment above `splitStage` still says the function
"returns `.blocked` with the split it produced". The body returns `.done` or `.skipped`.
Correct that paragraph the next time that file is open for another reason.

### What build 148 measured, and what changed for it

Build 148 on Balatro (iPhone16,1, iOS 27.0.1, app 0.1.0 (148)) ran stages 1–8 as build
145 did, skipped stage 9, and then failed stage 10 with "SwitchForge is not marked
executable". Two faults, both this project's rather than the game's:

- **The payload carried each module's bss.** `EmbedPlanner.plan` cut a module at
  `TEXT_END` and `PATCH_OFF` and kept the whole middle — which is rodata and data
  followed by bss. Balatro's `main` is 5.4 MB of content and a 277 MB hole of zeros, so
  the three modules came to 296.9 MB and could not fit the 32 MiB reservation. The
  middle is now trimmed of its trailing zeros before it is carried: everything a module
  holds is still there, and only the zeros a loader allocates for itself are left to the
  template.
- **The packaging stage refused a mode it sets itself.** `IPAPackager.check(executable:)`
  required the *source* file to carry an execute bit, while the mode the archive records
  comes from `ZipWriter.Entry.file(executable: true)` — and `packageStage` had already
  set that very file to 0755. A source whose bit is missing is now given one instead of
  stopping the run, and the read-back still refuses an archive whose recorded mode is
  not runnable.

Neither is device-proven. What the fix rests on is the unit tests in `App/Tests` and the
numbers the log itself reports: `needed` after trimming is what the reservation has to
cover.

### Build 151: the pipeline finished, and what the IPA was

Build 151 on Balatro produced `Balatro.ipa` — 7.6 MB compressed, and its note said the app
carries the game's rewritten code. The archive held **five entries and three files**: the
executable, `Info.plist` and `romfs.id`. Everything else the app is made of — `Assets.car`,
the localisations, any embedded framework — was left behind, because the package stage built
`Payload/<Game>.app` from a list that only ever named those three. A 36 MB app became a
3-file archive, which is why opening it looks like a copy of SwitchForge: it is
SwitchForge's binary with 19.4 MB of the game's code written into `__TEXT,__dmcode`.

The package stage now walks the running bundle and carries every file in it, except the
binary (replaced by the linked one), the top-level `Info.plist` (rewritten for the game),
the signature (`_CodeSignature`, `SC_Info`, `embedded.mobileprovision` — the sideloader makes
its own), `PkgInfo`, and anything named as the game's data. A nested `Info.plist` inside a
framework is carried; only the app's own is rewritten. The module's `CFBundleName` is set
with its display name and executable, and `IPAPackager` is now given the game-data image so
its "the image under another name" check actually runs.

**What that does not change.** The app still has no host: `App/Sources/Backend/Host/` holds
only `RomFSIdentity.swift`, so nothing answers the game's system calls and no shader was
translated. The IPA is a full app that carries the game's code and does not run it. Until
the `dm/host` tree is vendored, an IPA that plays Balatro cannot exist, and this file must
not be read as saying one does.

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
| Choose the base-game Program NCA | in source, unit-tested, CI-tested | `ProgramTitle`; **not yet run on a dump** — the Core Keeper re-run is the test |
| Decrypt ExeFS (Program NCA section 0) | in source, unit-tested, CI-tested, **device- and dump-tested** | build 70: 870 blocks, six files, all read back |
| Decrypt RomFS (Program NCA section 1) | in source, unit-tested, CI-tested, **device- and dump-tested** | build 70: six IVFC levels, 33,114 blocks, 37 files, all read back |
| Write the game-data image (`DMROMFS1`) | in source, unit-tested, CI-tested, **device- and dump-run** | build 70: 541,403,418 bytes, 42 entries, read back. Host mounting still unproven |
| Read a game-data image at run time | in source, unit-tested, CI-tested (the reader only) | the host's filesystem layer is missing |
| Mount the image in a host | not built | no host vendored. `romfs.id` can now be written (`RomFSIdentity`) and the host's real paths are named (`HostBundle`), but **nothing yet moves the image to `Documents/romfs.img`** — see [stages-7-10.md](stages-7-10.md) §6.1 |
| Merge a game update (BKTR) | not built | must be a virtual filesystem over two sections, not a rewrite. **Core Keeper's update NSP was read, not merged**, and its RomFS failure is diagnosed as update selection — see "What the real builds proved" |
| Read an XCI game card image | not built | |
| Rewrite modules (stage 6) | in source, merged | another agent's; its ownership is not touched here. It writes `Builds/<jobID>/rewrite/`, which `linkStage` reads. Unverified since the packaging stages landed, because CI has not run green on them |
| **Split** shaders out of the binaries (7a) | **in source, unit-tested, CI-tested** | `ShaderSplitter` reads three containers — the SDK's GLSLC output, NintendoWare's BNSH archives, and a bare control section paired with the code area beside it — and `EngineArchive` opens a Unity bundle (stored or LZ4) and an uncompressed Unreal pak so the shaders inside them reach the same readers. It writes the `BTCDBTCD` packages, `shader_map.tsv` and `shader_facts.tsv`, and `splitStage` writes them and reads every one back against the map. **Never run on a dump.** A CRI CPK and a Capcom PAK are recognised and named rather than read, and a compressed pak entry is refused by name, so a game whose shaders are in one of those says so |
| **Read** a split package (7b) | in source, unit-tested, CI-tested | `ShaderPackage`. A parser, not a splitter |
| **Translate** NVN to Metal (7c) | **not built**; routes analysed | the sources are in hand and the block is that the translator is a .NET binary — [stages-7-10.md](stages-7-10.md) §3.4 |
| Pack a shader library `b-<V>.img` | in source, unit-tested, CI-tested | `ShaderLibrary`; `V` is `dmsh_chain.py`'s, not this project's |
| Compile MSL on device | in source, **device-run** | `MTLDevice.makeLibrary(source:)`, self-test program only |
| Parse and validate a Mach-O | in source, unit-tested, CI-tested | |
| Append a segment, rewrite load commands | in source, unit-tested, CI-tested | `otool` accepts it; **`codesign --verify --strict` refuses it** on a real executable in CI, cause unknown. Kept so the measurement can be repeated by hand; **no CI step runs it** |
| Write into the reserved `__TEXT,__dmcode` section | in source, unit-tested, CI-tested, **proven on a real executable in CI** | `otool` lists the section, the marker is at the offset it reports, and `codesign --verify --deep --strict` accepts the result |
| `getsectiondata` finds a section in that reservation | built, packaged as a second IPA | **never sideloaded** — this is the gate |
| Generate the app executable (stage 9) | **in source, compiled by CI** | `EmbedPlanner` splits a module's bytes into `__TEXT,__dm<name>x0`, `__DM<name>W,__img` and `__TEXT,__dm<name>x1` at `TEXT_END`/`PATCH_OFF`; `BuildPipeline.linkStage` writes them into the template's reserved `__TEXT,__dmcode` with `MachOWriter.write`. **Never run.** The middle piece carries the module's rodata and data and drops the bss tail, which is zeros; a payload still past the 32 MiB reservation is `.skipped` by name, with both sizes, rather than truncated |
| Write `romfs.id` for the host | in source, unit-tested, CI-tested | the identity `romfs_id_same` compares, hashed as `romfs_identity.h` does. `packageStage` now writes one into the packaged app |
| Package the game into an IPA (stage 10) | **in source, compiled by CI** | `packageStage` builds `Payload/<App>.app` through `IPAPackager`, carries every file in the running bundle except the binary, the rewritten `Info.plist`, the signature and the game's data, rewrites the template's `Info.plist` to the game (`CFBundleExecutable`, `CFBundleName`, `CFBundleDisplayName`, `com.shplash.switchforge.game.<titleid>`) and writes the executable 0755. **Never run.** When stage 9 produced no executable it packages the app's own and the note says the app does not carry the game's code. The image still lands in `GameData/RomFS.img`, not `Documents/romfs.img`, so a vendored host would not find it |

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

What is already proven, in CI, on the executable that job built: the writer
**writes the marker into `__TEXT,__dmcode`**, a section the linker reserves
(`App/Sources/Backend/MachO/ExecutableReservation.c`). That route adds no load
command and moves no byte, so the executable keeps the one segment with execute
permission Apple allows. `otool` must list the section, the marker
(`53 57 46 4F 52 47 45`, "SWFORGE") must be at the offset it reports, and
`codesign --verify --deep --strict` must accept the result.

**All of that now passes.** Build 109, job `133456897192`, on `fix/audit-confirmed-defects`:

| What | Measured |
|---|---|
| The reservation | `__TEXT,__dmcode` at address `0x1000d0000`, file offset 851968, 1,048,576 bytes — the constant was 1 MiB then and is 32 MiB now |
| The rewrite | 7 bytes at that offset; **5 segments and 46 load commands before and after** |
| Segments that may execute | **1 — `__TEXT`** |
| `codesign --verify --deep --strict` | `valid on disk` / `satisfies its Designated Requirement` |
| The marker, at the offset `otool` reports | `53 57 46 4F 52 47 45` |
| The packaged IPA | 657,344 bytes, signed, carrying the rewritten executable byte for byte |

**The route this replaced did not work, and that is measured rather than argued.**
The writer used to append a second executable segment, `__DMPOCT`, with
`__DMPOCW,__img` beside it; `codesign --verify --strict` refused the signed result
on two consecutive runs, once with a one-megabyte virtual gap above `__LINKEDIT`
and once with the virtual ranges packed tight. Both explanations the project had
offered were therefore wrong, and **no cause has been established for the refusal** —
the in-place route removes the shape upstream refuses to produce, which is not the
same as knowing why it was refused. The append route is still in the code
(`MachOWriter.append`, and `Scripts/macho-poc`'s other modes) so the measurement can be
repeated by hand, but **no CI step runs it**; CI builds and checks the in-place route
only. What that route used to break *is* fixed and enforced: dyld requires the load
commands to list the segments in the order of their bytes and their addresses,
`MachO.validate` now refuses what dyld refuses (`checkSegmentOrder`), and the writer
holds `__LINKEDIT`'s command back so it is written last. A file from that route is
therefore refused by the signer, which is the measurement it exists for.

What is not proven: that iOS loads such an executable and that
`getsectiondata("__TEXT", "__dmcode")` returns those bytes on the device.
`SwitchForge-machotest.ipa` exists for exactly that run, and Settings › Executable
performs the check. **Nobody has sideloaded it.** Until someone does, the gate stays
closed — but it is now closed on one question rather than two.

The structural problem, recorded in full in
[executable-generation.md](executable-generation.md): upstream's `loader.c` looks up
`__TEXT,__dm<name>x0`, and a section's `segname` must name the segment holding it, so
the game's code has to live under `__TEXT`. SwitchForge reserves space there at link
time and writes into it afterwards, which is the same place upstream puts it and
costs a template as large as the reservation, for every game.

**The reservation is 32 MiB.** `SwitchForgeCodeReserve` in
`App/Sources/Backend/MachO/ExecutableReservation.c` was raised from 1 MiB in this
session; the measurement is in "What changed in this session". `linkStage` still refuses
to write past it — `.skipped` now, with both sizes in the note — so a game whose code
exceeds 32 MB is left out of the app by name, never truncated. A finished host would
reserve what the module it carries needs; 32 MiB is the figure that covers the one game
measured, and going higher costs that many zero bytes in every build.

## Decisions already made, not to be relitigated

- **Native Swift ExeFS and RomFS.** No extraction dependency was added. The
  alternative was a wrapper over a C library, which buys nothing on device.
- **The game-data image is upstream's `DMROMFS1` layout**, so that a vendored host
  can read it unchanged: 32-byte header, file bytes, then 24-byte index entries and a
  name pool, index written last so a truncated copy is refused rather than mounted.
  Every guard the host's loader states is satisfied by the bytes (transcribed and
  tested); the loader itself has not been run against one.
- **No linker, no SDK, no proprietary binary shipped.** The game's bytes are written
  into a section the template reserves, and the template is one this project's CI
  builds once.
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
- **`codesign` strict validation, and what is *not* known about it.** Appending a
  second executable segment (`__DMPOCT`) produced a bundle that signed and then failed
  `codesign --verify --strict` with `main executable failed strict validation`, while
  the unrewritten app IPA signed by the same step in the same run passed. Two
  explanations were offered and **both were measured wrong**: a one-megabyte virtual
  gap above `__LINKEDIT` (`6e5fb19`), and virtual ranges packed with no gap at all
  (`ba8aaa7`). The cause has never been established, and this file must not offer a
  third one. What the project does instead is avoid the shape: the writer now fills
  `__TEXT,__dmcode`, a section reserved at link time, so the executable keeps the one
  segment with execute permission it was linked with.
- **The CI concurrency group can be held by an orphaned run** that no runner will
  ever receive a cancel for, and every later push then queues behind it without
  registering a check. The escape hatch is bumping the group suffix in
  `build.yml`; it is at `switchforge-ipa-v7`, and the group is per ref so a pull
  request cannot cancel the run that publishes from `main`.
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
  a build may use, and the message for each refusal), and `NSO` (a module's header,
  segments, build ID, and its LZ4 blocks).
- `App/Sources/Backend/CancellationToken.swift` — the stop signal the detached work
  actually asks.
- `App/Sources/Backend/PipelineRunner.swift` — the stage loop: order, the stop rule and
  the cancellation checkpoints, with the stage bodies passed in.
- `App/Sources/Backend/Archive/GameDataArchive.swift` — the `DMROMFS1` writer and
  reader.
- `App/Sources/Backend/Shaders/` — `ShaderSplitter` (finds a shader program in a
  GLSLC output, a BNSH archive, or a bare control section, and writes the packages and
  the two maps), `ShaderPackage` (reads them back), `ShaderLibrary` (`b-<V>.img`), and
  `EngineArchive` (a Unity bundle or an uncompressed Unreal pak, opened so its entries
  reach the same scanners; CPK and Capcom PAK are named, not read).
- `App/Sources/Backend/Host/` — `RomFSIdentity.swift`, and nothing else. There is no
  host; see "The next action, in order" § 6.
- `App/Sources/Backend/MachO/` — `MachO` (parse and validate, including dyld's segment
  order), `MachOWriter` (write into a reserved section; `append` is kept for
  comparison), `EmbedPlanner` (how a module's bytes are cut into the pieces the writer
  fills), `ExecutableReservation.c` (the `__TEXT,__dmcode` section the linker
  reserves), `MachOSelfTest` (the device-side `getsectiondata` check).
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
- `.github/workflows/build.yml` — two jobs: `sources` on `ubuntu-latest`, then `build`
  (tests, the Mach-O experiment on the real executable, app IPA attached, machotest IPA
  built and attached). `.github/workflows/release.yml` publishes to the draft `builds`
  release.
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
- **"Generate the app executable: designed, not built."** Superseded: it is written
  (`EmbedPlanner`, `BuildPipeline.linkStage`) and compiles in CI; it has never been run.
- **"CI is green on `main` and was green on each branch before its merge."**
  Superseded twice: it was green on `2ee20af`, and the two commits after it are red.
  See "Where the repository stands".
- **"The reservation is 1 MiB, and is already too small."** Superseded: it is 32 MiB,
  chosen from the module sizes measured on the device at build 130. See "What changed in
  this session".
- **"Stage 7 stops the pipeline until the translator exists."** Reversed deliberately: a
  `.blocked` stage ends the whole run, so no game could ever reach stages 8–10. Stage 7
  now reports what it did and says the shaders are untranslated.
- **"The append route's output signs and passes `codesign --verify`."** Measured
  false twice; see the gate section. The in-place route is the design.

What has *not* been superseded, and must not be read as if it had: no host has
mounted the image, `getsectiondata` has never been exercised on a device, and no game
has been converted to an IPA by any means. What is written after the image is code
that has never run; nothing after the image is evidence.

## What has never been done, at all

- **A green CI run on the current `main`.** The run on `b7513cc` is red and its log has
  not been opened; every "CI is green" sentence in this file is about `2ee20af`.
- **A host mounting the image.** No nxnative host has read a SwitchForge image, and
  the host's own C loader has never been compiled against one. The host's sources are now
  **vendored** in `Host/` — `Host/host/` (the HLE, `loader.c`, `romfs_image.h`),
  `Host/gfx/nvn/` (`nvn_mtl.m`, `nvn_thunks.S`), `Host/gfx/msl/` (the Metal shaders),
  `Host/gfx/tex/`, `Host/ios/Sources/` and `Host/ios/tools/` — and
  [host-port.md](host-port.md) records what upstream's own build does with them and the
  order the port has to happen in. **None of it is compiled by this project's target yet**;
  vendored is not built.
- **`getsectiondata` on a device.** `SwitchForge-machotest.ipa` has never been
  sideloaded, so the executable gate is untested.
- **A game executable, or an IPA holding one, that has ever been run.** Stages 9 and 10
  compile in CI — first on `b7513cc` — and have never been run on a device. Stage 7's
  splitter is written, compiles and has never been run on a dump, and its translator —
  NVN to MSL — is not written at all; the reasons it was refused twice are in
  [stages-7-10.md](stages-7-10.md).
- **A re-run of Core Keeper against the selection fix.** The cause is diagnosed from the
  source; the dump has not been put through the fixed build.
- **Any title other than the two that have been run** — *The King is Watching* and
  *Balatro* — **and no update, DLC, XCI, NSZ or XCZ.** Two dumps, one device.

## The iPhone test the executable gate needs

The gate is one question: will iOS load an app whose `__TEXT` bytes were changed after
signing, and will `getsectiondata("__TEXT", "__dmcode")` return the bytes written
there? CI already proves the file is structurally valid — `otool` and
`codesign --verify --deep --strict` both accept it, and it counts the segments that
may execute to confirm there is exactly one. Only a device can prove it loads.

Everything needed is built by CI, so no Mac is involved:

1. **The artifact.** On the `builds` draft release, the asset named
   `SwitchForge-machotest-<version>-<build>.ipa`. Not the main app IPA: that one has
   the reserved section but no marker in it. The machotest build's bundle id is
   `com.shplash.switchforge.machotest`, so it installs beside the normal app.
2. **Sideload it** with SideStore, AltStore or LiveContainer, as usual. Turn on
   **Increased Memory Limit** if the sideloader offers it.
3. **Where to look.** Open the app, go to **Settings**, find the **Executable** section,
   and tap **Check the executable's sections**. That runs the check and reports what it
   found.
4. **What proves success.** The report says the section `__TEXT,__dmcode` holds bytes
   matching `53 57 46 4F 52 47 45` ("SWFORGE"), in the file and in the loaded image.
   That is the gate open.
5. **If it fails,** the screen says which part failed. Share the diagnostics report from
   that screen — it records the Mach-O header fields the lookup used and the error, and
   contains no key material and no game data.

**What it means either way.** Success proves an app can carry its own code in `__TEXT`
after linking, so the product is possible. Failure says the write has to happen where
nothing is signed yet, which changes the template and nothing else in the pipeline.

**Status: not run.** Nobody has sideloaded it. Until someone reports back, the gate is
closed and nothing in this file should be read as saying otherwise.

## The host, in the app

The nxnative host is no longer vendored-and-unbuilt. It is:

- **compiled.** The `host` job builds every one of its 263 C, Objective-C and assembly sources
  for `iphoneos` — iOS 26.0, `-mcpu=apple-m1`, ARC on the `.m` files, gnu11 on the `.c` files
  — and names each file that compiled and each that did not.
- **linked.** Those objects plus `Host/ios/Sources/*.swift` go through `swiftc`. That is what
  resolved `dm_show_launcher` and `dm_game_menu`: both are `@_cdecl` definitions in
  `Launcher.swift` and `GameMenu.swift`, not C, so a link of the C and Objective-C sources
  alone could never have found them. The other two undefined symbols in that first link
  (`CTFontCreateUIFontForLanguage` and the three `CTFontGet*` metrics) were CoreText, used by
  `DmGamepad.m` for its labels.
- **in the app.** `project.yml` compiles the same trees into the `SwitchForge` target at iOS 26,
  with the host's header paths, `-Dmain=dm_main` on `Host/host/main.c` and
  `-Dmain=dm_ios_app_main` on `Host/ios/Sources/main.m`. The app is one executable and nothing
  of the host sits in a library the linker could leave out.
- **reachable.** `App/Sources/Host/HostRuntime.swift` calls `dm_ios_main()` when the player taps
  Play and presents `front_ios_root()` — upstream's own picture, touch gamepad, settings screen
  and in-game menu. `dm_ios_main` is the boot half of `main.m`, split out of `main` so SwiftUI's
  `@main` stays the app's only entry point.

What is still missing before a game runs, in order:

1. **The loader.** `loader.c` still expects the game's modules from the symbols `gen_embed.py`
   wrote. It has to read them out of `__TEXT,__dmcode`, where the pipeline puts them, instead.
   Nothing loads them in the app yet.
2. **The host's tables.** It reads `dm/shader_map.tsv`, the `msl/` libraries and the optional
   `pso/` archive from the app bundle, which a sideloaded app cannot write. `main.m` sets
   `DM_MSL_DIR` and `DM_NVN_SHMAP` with `setenv(..., 0)`, so a value the app sets first wins;
   that, or a copy into the bundle at build time, is how they have to arrive.
3. **Balatro's shaders.** `hle_gl.m` compiles, but its shader library comes from a
   `DM_GL_CAPTURE` run of the game on a Mac, translated by `gl_shaders.py` with glslang.
   Nothing on the phone produces either half yet.
4. **Then the phone.** Run Balatro, read `Documents/log.txt`, and only then say what happened.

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
