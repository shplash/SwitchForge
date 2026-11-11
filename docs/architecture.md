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
  Builds/               build working output (empty until stages write to it)
  Cache/                reusable stage output (empty until stages write to it)
```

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

1. **import** — scans the game folder, identifies each file by its header
   (`PFS0`, `HEAD` at 0x100, `NUP`), parses the `PFS0` entry table, decrypts each
   NCA header with `header_key`, totals sizes, and refuses to start if the device
   does not have twice the game's size plus 10 GB free. *Works.*
2. **keys** — decrypts every NCA header and checks that the key area keys those
   headers name are present. A key file is proven against the game, not against
   itself. *Works.*
3. **extract** — decrypts section 0 of the Program NCA and writes its ExeFS
   modules to `Builds/<job>/extract/ExeFS`. The decryption is accepted only when
   the section's own SHA-256 master hash matches, every data block then has to
   match its entry in that hash table, and nothing is written before both pass;
   each written file is read back and compared. The note names the key derivation
   and cipher that worked. *Works for ExeFS; RomFS is not built.*
4. **rewrite** — patch the Switch modules. *Blocked: upstream's rewriter and a
   game profile are not vendored.*
5. **split** — find and translate shaders. *Blocked: needs upstream's splitter,
   Ryujinx's translator and SPIRV-Cross.*
6. **metal** — compile MSL on the device. *Works, on the built-in self-test
   program; the note says so explicitly.*
7. **link** — link the host and the game's code into a Mach-O. *Blocked: no
   linker and no SDK on iOS.*
8. **package** — write `Payload/`, sign, zip. *Blocked: nothing to package.*
9. **data** — write the split data archive. *Blocked: depends on RomFS
   extraction.*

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
- Stages are meant to be idempotent and to publish their output by rename, so a
  kill mid-stage leaves either the old output or the new one. Upstream does
  exactly this: `romfs_image.py` "publishes by rename only after the source stays
  stable", and `shader_cache.py` writes each shader's entry "in one transaction,
  so a stop leaves all of it or none".
- Cache keys must include everything that changes the output — the game, the
  tool versions and the profile's tables. Upstream's `b-<chain>.img` stamp
  records the game and a digest of the profile's inputs for exactly this reason.

## Extending it

To make a blocked stage work:

1. Implement it in `BuildPipeline` as a function returning an outcome.
2. Write its output under `Builds/<job>/<stage>/` and publish by rename.
3. Add its cache key to whatever records the inputs it depends on.
4. Change the stage's `detail` in `StageCatalog` to describe what it now does.
5. Update `docs/technical-research.md` and `docs/compatibility.md`, because the
   app's honesty about its own capabilities is the thing most worth keeping.
