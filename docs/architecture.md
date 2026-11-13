# Architecture

SwitchForge is a SwiftUI app with a backend that performs the conversion stages
one at a time, in order, and reports what each one did or what it is missing.

## Layers

```
App/Sources/
  SwitchForgeApp.swift      entry point
  Model/
    Models.swift            GameRecord, BuildJob, BuildStage, log lines
    Storage.swift           where files live, free-space checks
    AppModel.swift          observable state, imports, build orchestration
  Backend/
    PackageInspector.swift  reads a package's own header bytes
    KeyFileInspector.swift  reads the key *names* out of prod.keys
    MetalCompiler.swift     compiles MSL on the device
    BuildPipeline.swift     the stages, one function each
    Package/
      PFS0.swift            a PFS0 container: NSP, ExeFS, Logo
      NCAHeader.swift       the decrypted NCA header, and FileRangeReader
      NCADecryptor.swift    key candidates, the FS header, HierarchicalSha256
      PackageScanner.swift  what a package turned out to hold
      KeySet.swift          prod.keys, in memory for one operation
      AESXTS.swift          AES-XTS with the Switch's tweak layout
      AESCTR.swift          AES-CTR with an explicit counter
      SectionReader.swift   decrypted reads in aligned chunks, XTS or CTR
      ExeFSExtractor.swift  section 0 → modules, verified and read back
      IVFC.swift            the RomFS integrity chain, verified level by level
      RomFS.swift           the RomFS metadata walk
      RomFSExtractor.swift  section 1 → files, staged, manifested, published
    MachO/
      MachO.swift           a 64-bit executable parsed, and its layout checked
      MachOWriter.swift     a segment and its sections appended to one
      MachOSelfTest.swift   whether this build's own executable carries them
    Archive/
      GameDataArchive.swift a game's data as one DMROMFS1 image plus a manifest
    Host/
      RomFSIdentity.swift   the romfs.id the host compares its game data against
    Shaders/
      ShaderPackage.swift   a split shader package (BTCDBTCD), indexed by key
      ShaderLibrary.swift   a game's compiled libraries as one b-<chain>.img
    IPA/
      ZipWriter.swift       a streaming zip writer, and a reader that does not load it
      IPAPackager.swift     Payload/<App>.app, proved by reading it back
  Views/
    RootView.swift          tabs, shared small views, colour and symbol maps
    LibraryView.swift       imported games and their files
    NewBuildView.swift      choose a game, see the stages, start
    BuildsView.swift        history, per-stage outcome, log, export
    StorageView.swift       usage per folder and free space
    SettingsView.swift      keys, Metal self-test, about
```

The UI never touches the filesystem or Metal directly. Everything goes through
`AppModel`, which owns the storage layout and calls into `BuildPipeline`. That
keeps the backend replaceable: swapping the pipeline for a Linux runtime, or for
a native implementation, changes `BuildPipeline` and nothing else.

## Data on disk

Everything lives under the app's `Documents/SwitchForge/`:

```
SwitchForge/
  library.json          [GameRecord]  — the library
  builds.json           [BuildJob]    — the last 20 builds
  Games/<uuid>/         the imported package files, one folder per game
  Keys/prod.keys        the user's key file
  Keys/keys.json        KeyFileSummary — key names only, never values
  Builds/<job>/extract/ExeFS/         the Program NCA's modules
  Builds/<job>/extract/ExeFS.partial/ staging, only while that stage runs
  Builds/<job>/extract/RomFS/         a published RomFS: files/ + manifest.json
  Builds/<job>/extract/RomFS.partial/ staging: files/ + checkpoint.json
  Builds/<job>/data/GameData/         an image: RomFS.img + archive.json
  Cache/                reusable stage output (empty until stages write to it)
```

Two folders in the app claim to hold a finished output, and each says so with a
manifest that covers itself: a published `RomFS`, whose `manifest.json` records
every file's path, length and SHA-256 plus the source's identity, the section it
came from, the key *label* that opened it and the extractor's version; and a
published `GameData`, whose `archive.json` records the image's size, its index
offset and size, the index's SHA-256, the `DMROMFSID1` identity line the host
compares, and every file's hash. Reading either back and re-hashing what it claims
is what `verifyPublished` and `GameDataArchive.verify` do, and nothing treats a
folder as complete without it. The `.partial` folders beside them are work in
progress; they are never mistaken for a result.

`UIFileSharingEnabled` and `LSSupportsOpeningDocumentsInPlace` are on, so the
folder is reachable in Files, which is also how a split data archive will be
imported once that stage exists.

Key values are read only to be discarded. `KeyFileInspector` splits each line at
`=`, keeps the left side, and never stores, logs or exports the right side. The
copy at `Keys/prod.keys` is what a later extraction stage will read; it is never
included in an export or a build artifact.

## The stage model

`BuildStage` is a plain value: an id, a title, a description, a state and a note.
`StageCatalog` produces the list for a pipeline kind. `BuildPipeline.run` maps a
stage id to an implementation that returns one of four outcomes:

| Outcome | Meaning | UI |
|---|---|---|
| `.done(note)` | The stage ran and produced what it claims | green check, note shown |
| `.skipped(note)` | Deliberately not run | grey dash |
| `.blocked(note)` | Cannot run yet; the note says why | orange stop, build stops |
| `.failed(note)` | Ran and broke | red cross, build stops |

A `.blocked` or `.failed` stage stops the run and every later stage is marked
`.skipped`. This is deliberate: a build that continues past a blocked extraction
would show a progress bar creeping towards a finished IPA it will never produce.

### The stages

The order is `StageCatalog`'s, and a stage only reports `.done` when it produced
what its note claims.

1. **import** — scans the game folder, identifies each file by its header
   (`PFS0`, `HEAD` at 0x100, `NUP`), parses the `PFS0` entry table, decrypts each
   NCA header with `header_key`, totals sizes, and refuses to start if the device
   does not have twice the game's size plus 10 GB free. *In source, unit-tested,
   device-tested.*
2. **keys** — decrypts every NCA header and checks that the key area keys those
   headers name are present. A key file is proven against the game, not against
   itself. *In source, unit-tested, device-tested.*
3. **extract** — decrypts section 0 of the Program NCA and writes its ExeFS
   modules to `Builds/<job>/extract/ExeFS`. The decryption is accepted only when
   the section's own SHA-256 master hash matches, every data block then has to
   match its entry in that hash table, and nothing is written before both pass;
   the modules go into `ExeFS.partial`, each is read back in bounded pieces, and
   only then is that folder renamed into place, so a stopped run leaves the
   previous extraction alone. The note names the key derivation and cipher that
   worked. *In source, unit-tested, device-tested and real-dump-tested: 870 blocks,
   six files, all read back.*
4. **romfs** — decrypts section 1 of the Program NCA and writes the game's data to
   `Builds/<job>/extract/RomFS`. It verifies IVFC's chain instead of
   HierarchicalSha256: the master hash covers level 0, level *i* is covered by the
   hash table at level *i-1*, and the final short block is hashed zero-padded to a
   whole block. Output is transactional — a staging folder, per-file read-back in
   1 MiB pieces, a self-checking manifest, and only then a rename into place — and
   a stopped run resumes from a checkpoint that names the source and holds no key
   material. *In source, unit-tested, reference-checked against hactool, and
   device-tested and real-dump-tested: six IVFC levels, 33,114 blocks, 37 files, all
   read back. Base game only: an update's BKTR RomFS is refused by name.*
5. **data** — turns that published extraction into the game's data image: one
   `RomFS.img` in nxnative's `DMROMFS1` layout, whose entries are breadth-first with
   each directory's children sorted, so a path is a binary search per component. The
   index is written last, so a truncated copy is refused rather than mounted. It sits
   here, before the code stages, because it depends only on the extraction and
   because it is what keeps a 15 GB game from being a 15 GB IPA. *In source,
   unit-tested, and device-run and real-dump-run: 541,403,418 bytes written and read
   back. Its output satisfies every guard in nxnative's `romfs_image_open`, but that
   loader has not been compiled against it and no host has mounted it.*
6. **rewrite** — patch the Switch modules. *Blocked: upstream's rewriter and a
   game profile are not vendored.*
7. **split** — find and translate shaders. *Blocked: needs upstream's splitter,
   Ryujinx's translator and SPIRV-Cross.*
8. **metal** — compile MSL on the device. *In source; works on the built-in
   self-test program, and the note says so explicitly.*
9. **link** — write the game's code into the executable. *Blocked on the host
   template being vendored, but no longer on the writing itself: `MachOWriter`
   appends a segment and its sections to an already-linked executable and is run
   against the real app executable in CI. The design and the one experiment that
   settles the rest are in
   [executable-generation.md](executable-generation.md).*
10. **package** — write `Payload/`, sign, zip. *Blocked: nothing to package.*

## Why a generic app cannot host any game

This is the constraint that shapes everything else, and it is worth restating in
the architecture document because it rules out the obvious design.

nxnative does not load a game's code as data. `dm/ios/tools/gen_embed.py` turns
the rewritten modules into an assembly file that the app executable is **linked**
with, so the game's code becomes sections of the binary. The bundle ID, display
name, icon, shader tables and launcher settings are all derived from that one
game.

So the product cannot be "one app plus a game file". It has to be one app per
game, produced on the device. That makes the linker — not the UI, not the shaders
— the critical path, and it is why `docs/technical-research.md` spends its
longest section on it.

## Interrupted builds

iOS suspends apps in the background and can kill them without warning. The
architecture assumes this:

- A build is a sequence of stages with explicit outcomes, so a resumed build can
  start from the first stage whose output is missing rather than from zero.
- On launch, any `BuildJob` still marked `.running` is rewritten as `.failed`
  with a note that the app stopped. A frozen progress bar would be a lie.
- Stages publish their output by rename, so a kill mid-stage leaves either the old
  output or the new one. RomFS does exactly this: it extracts into
  `RomFS.partial`, reads every file back, writes a manifest, checks the manifest,
  and only then renames the staging folder into place, moving any previous
  extraction aside first and putting it back if the rename fails.
- RomFS extraction is also resumable. `RomFS.partial/checkpoint.json` records the
  source's identity — package name and size, member and its offset, the Program
  NCA's title, the section's index, offset and length, the key *label*, the RomFS
  geometry, the chunk size and the extractor's own format number — together with
  the hash of every file already written. A later run with the same identity
  re-checks those files and writes only the rest; a run with a different identity
  discards the staging folder rather than mixing two extractions. No key value is
  ever written: the label names a derivation, not a secret.
- Cache keys must include everything that changes the output — the game, the
  tool versions and the profile's tables. Upstream's `b-<chain>.img` stamp
  records the game and a digest of the profile's inputs for exactly this reason.
- Every build writes a **detailed log** as it runs:
  `Builds/<job>/diagnostics.log`, streamed event by event through
  `Diagnostics.swift` rather than assembled at the end, because a killed build's
  log is exactly the one that matters. It is the only witness a failure on a phone
  has, since there is no debugger behind it. It is bounded (64 MB, and a sampled
  per-file trace) and it cannot carry key material: the section reader reports its
  key's *length*, never its bytes. `docs/troubleshooting.md` says what is in it.

## Extending it

To make a blocked stage work:

1. Implement it in `BuildPipeline` as a function returning an outcome.
2. Write its output under `Builds/<job>/<stage>/` and publish by rename.
3. Add its cache key to whatever records the inputs it depends on.
4. Change the stage's `detail` in `StageCatalog` to describe what it now does.
5. Update `docs/technical-research.md` and `docs/compatibility.md`, because the
   app's honesty about its own capabilities is the thing most worth keeping.
