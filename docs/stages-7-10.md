# Stages 7 to 10: shader translation, Metal libraries, linking and packaging

This is the architecture report for the second half of the conversion, written before the
decisions it describes were made rather than after. It states what upstream does, what
this project implements, what it does not, and the interface stage 6 has to meet.

The rule behind all of it: **a stage reports an outcome it can back with an output.** A
stage that has only its scaffolding says so, in `BuildPipeline`, with the reason.

Status at the time of writing:

| Stage | What it does | This project | Runs on the phone |
|---|---|---|---|
| 6 | Rewrites the game's modules and supplies the game profile | another agent's; not touched here | — |
| 7a | Splits the game's shaders out of its binaries | **not ported** (upstream scanners) | would |
| 7b | Reads a split package | **built** (`ShaderPackage`) | yes |
| 7c | Translates NVN to Metal | **not possible as upstream does it** (`dmsh_xlate`) | no |
| 8 | Compiles Metal, packs `b-<chain>.img` | **built** (`ShaderLibrary`); compilation is `MetalCompiler` | yes |
| 9 | Links the rewritten modules into an executable | **partly** (`MachOWriter`); no on-device compiler | no |
| 10 | Writes the IPA | **built** (`IPAPackager`, `ZipWriter`) | yes |

Nothing below claims a stage works because its code exists. Each claim names the test
that proves it, and every test runs on synthetic fixtures: no game, no key, no device.

---

## 1. Where the stages sit

```
   stage 4/5            stage 6                stage 7
  ExeFS + RomFS  ──▶  rewritten modules  ──▶  shader packages + map
  (extracted)         + game profile            │
        │                                      ▼
        │                             stage 7c translation  (NOT portable)
        │                                      │  MSL + reflection
        │                                      ▼
        │                             stage 8 Metal compile + b-<chain>.img
        │                                      │
        ▼                                      ▼
   Documents/romfs.img  ──────────────▶  stage 9 link: executable
   (+ romfs.id in the bundle)                     │
                                                  ▼
                                          stage 10 IPA
                                     Payload/<App>.app/
```

Two facts shape the whole design:

1. **The game's data is never in the app.** `dm/ios/Sources/main.m` mounts
   `Documents/romfs.img`; the bundle carries only `romfs.id`, the identity it compares
   against. A 15 GB image inside an IPA is a file no phone can install, and it is the
   user's own game in an archive that is trivial to pass on. Stage 10 refuses it.
2. **Nothing on this list can shell out.** An iOS app cannot `exec`, so every tool
   upstream runs as a separate program — `shader_split.py`, `dmsh_xlate`,
   `dmsh_build.py`, `clang`, `ld64.lld` — has to be reimplemented in-process or is not
   available. That single constraint decides which half of stage 7 exists.

---

## 2. The stage-6 interface, established from upstream

Stage 6 is the module rewriter (`patch_nso.py` plus a game profile: build IDs, cuts,
hooks). It is owned by another agent and is not modified here. What stages 7 to 10 need
from it is a small, explicit contract, because it is the seam where two people's work
meets.

### 2.1 What stage 7 needs from stage 6

Stage 7's *extraction* half scans the game's own binaries for NVN shader programs. It
does not need rewritten code; it needs the **original** modules and the profile:

| Input | From | Why |
|---|---|---|
| The ExeFS modules as extracted | stage 4 | the scanner walks them for shader blobs |
| `main`'s NSO, named as the ExeFS entry names it | stage 4 | engine identification is by build ID |
| The game profile: build IDs, the engine the title uses | stage 6 | `shader_split.py` picks a scanner per engine |

The profile is a *table*, not code: the scanner selection is a lookup by build ID. So
the interface is: **stage 6 publishes, per build ID, the engine name and the entry point
the scanner starts from.** Anything more specific than that is stage 7's business.

### 2.2 What stage 9 needs from stage 6

Stage 9 embeds the rewritten modules into the app executable as Mach-O sections, the way
upstream's `gen_embed.py` does. From `gen_embed.py`'s own section layout, the contract is:

| Field | Meaning | Example |
|---|---|---|
| `tag` | the program tag, empty for a single-program app (`DM_EMBED_TAG`) | `""`, `"p1"` |
| `name` | the section base name | `"nro"`, `"main"` |
| `payload` | a file holding the bytes to embed | `.../rewrite/main.bin` |
| `writable` | whether it needs the `__DM<tag><name>W` segment | `true` |

For each entry, `gen_embed.py` produces:

```
__TEXT,__dm<tag><name>x0    the header half
__DM<tag><name>W,__img      the writable half, when `writable`
__TEXT,__dm<tag><name>x1    the tail half
__TEXT,__dm<tag><name>x2    optional, for a three-part layout
```

with 16 KB (`PG = 0x4000`) alignment throughout, and `-Wl,-segprot,__DM<tag><name>W,rw,rw`
when a writable segment is present. NROs are packed separately into
`__TEXT,__dm_nro_x0` / `__DM_NRO_W,__img` / `__TEXT,__dm_nro_x1` with their table in
`__DATA,__dm_nro_tab`.

**So the interface stage 6 owes stage 9 is a list of `(tag, name, payload, writable)`
plus the NRO table bytes, and nothing else.** Stage 9 does not parse the payload; it
appends it. That is what makes the seam cheap: a change to the rewriter cannot break the
linker, and a change to the section layout cannot break the rewriter.

### 2.3 What stage 10 needs

The app's name (folder and executable are one name), the executable, the `Info.plist`,
and `romfs.id`. The name decides `CFBundleExecutable`, so stage 6's tag cannot change it
after the plist is generated.

### 2.4 Decisions the other agent has to make

These are not mine to make, and each one changes something downstream:

1. **The chain version string.** The host looks for `<App>/msl/b-<chain>.img`. The string
   comes from `dmsh_chain.py` upstream, and stage 8 writes it while stage 10 places it.
   Whoever produces it, both stages have to agree on it. Until it is decided, stage 8
   takes it as a parameter (`ShaderLibrary.write(files:chain:output:)`).
2. **The program tag.** A multi-program app needs `DM_EMBED_TAG` and `msl/p<N>/`
   (`HostBundle.shaderFolderPath(program:)`). A single-program app needs neither, and
   `""` must mean "no tag" rather than "a tag that is empty".
3. **Whether rewritten modules are still NSO containers.** Stage 9 appends bytes and
   does not care. `loader.c` does care: it reads them at run time. If stage 6 flattens
   them, that is stage 6's contract with the host, not stage 9's.
4. **Where stage 6 publishes its output.** Stages 9 and 10 find their inputs by the build
   job's folder: `Builds/<jobID>/extract/ExeFS`, `extract/RomFS`, `data/GameData`. The
   rewrite belongs beside them as `Builds/<jobID>/rewrite/`, and the shader work as
   `Builds/<jobID>/shaders/`. This is a convention, not an enforced interface, and it is
   the cheapest thing to agree on now rather than later.

---

## 3. Stage 7: splitting and translating shaders

### 3.1 The container, which is built

`ShaderPackage` reads and indexes the format `shader_split.py` writes:

```
record   'BTCDBTCD' + header to 0x38 + the code area + the control section
+0x08    the key, 8 bytes
+0x28    the control section's length, little-endian u32
+0x2c    the code area's length, little-endian u32
```

A package is one file per stage and source group, `<stage>_<group>.bin`, holding one
record per key. Three properties are load-bearing and each has a test:

- **A record is found by its key, never by its index.** `dmsh_build.py` refuses a package
  whose records do not carry the map's keys, so a package from a different split stops
  the build instead of translating a neighbour's bytes (upstream issue #1841).
  `ShaderPackage.record(at:key:index:)` is the only lookup.
- **The key is `sha256(first 0x880 bytes of the control section + the code area)[:16]`.**
  Many shaders share a control section and differ only in their code, so a key taken from
  the control section alone would select the wrong library.
- **A record's payload can contain the marker.** Shader machine code is arbitrary bytes.
  The scan skips a candidate that falls inside a record it has already accepted, because
  otherwise one coincidence of eight bytes would make a whole package unreadable.

The index is built in bounded chunks with seven bytes carried across each boundary, so a
4.25 GB package (Pokopia's `ps_rdb.bin` has 105,118 records) is never read whole.

### 3.2 `shader_map.tsv`, which is provisional

Two columns are confirmed from `dmsh_build.py`'s own comments: **column 3 is the stage
and column 4 is the key**, one-based. The others are read and kept but not interpreted.
This is marked provisional in the code and here, because guessing at an unread column is
exactly the kind of claim that turns out to be wrong later.

The stage words accepted are `vs hs ds gs ps cs ts ms`. `ts` and `ms` are not in
`shader_split.py`'s package list, so a map naming one has no package to match — but
refusing the row would be a claim about upstream that this project cannot support.

### 3.3 The extraction half is not ported

`shader_split.py` is 3,540 lines across roughly two dozen engines. Each engine's scanner
knows where that engine keeps its shader programs in the binary. This is not a format
that can be inferred from a sample; it is per-engine knowledge, and reimplementing it
without the source in front of us would produce something that looks right on one game
and silently finds nothing on the next.

So stage 7's first half is **not built**, and `BuildPipeline.splitStage` says so with
that reason rather than reporting a success it cannot back.

### 3.4 The translation half cannot run on the phone

Upstream translates NVN's programs to Metal with `dmsh_xlate`, a committed .NET
NativeAOT binary built from Ryujinx's shader translator. An iOS app cannot `exec`
another program, so that binary cannot run here at all — not slowly, not with a
workaround. Porting the translator means porting Ryujinx's SPIR-V backend and then a
SPIR-V-to-MSL stage; that is a project in its own right and is not started.

**This is the single biggest blocker in stages 7 to 10.** Everything downstream of it —
the library image, the identity, the archive — is built and tested, and none of it can
produce a playable game until the translator exists.

---

## 4. Stage 8: the Metal library

`ShaderLibrary` writes `b-<chain>.img`, the one file the host mounts and reads in place
through `dm/gfx/nvn/msl_image.h`. It is the `DMROMFS1` layout — the same one the game-data
image uses — with one flat folder of files:

```
<key>_b.metallib   the compiled library, named for the shader key
<key>_b.json       the replay reflection dmsh_build.py writes
*.tsv              the tables
```

with each file's data aligned to `ALIGN = 16`, because Metal is handed a pointer into the
mapped file. `.metal` sources are excluded: `shader_lib.py`'s `APP_SUFFIXES` is what an app
carries, and a Mac build's sources are not.

Three checks, and the third is the one that matters:

1. The writer reads its own image back and compares every file byte for byte, and only
   then renames `.part` into place.
2. `ShaderLibrary.read` enforces the host's rules — one flat root run, children in name
   order, names the loader accepts, every file inside the data region.
3. **`HostImage`, the transcription of `romfs_image_open`, is run over the writer's
   output.** The writer and the reader were built from the same one-page description of
   `DMROMFS1`, so a round trip through both would pass even if both had the same rule
   wrong. That is exactly how the NCA counter bug shipped in `85f3c84`. The host's rules,
   transcribed separately, are the only check that could catch it.

Metal compilation itself is `MetalCompiler`, which already runs on the device and is
exercised by the `metal` stage's self-test. What is missing between "MSL source" and
"`b-<chain>.img`" is not the compiler; it is the MSL, which stage 7c cannot yet produce.

---

## 5. Stage 9: linking

`MachOWriter` appends Mach-O segments to an executable that is already linked, and moves
`__LINKEDIT` last in the file so that `codesign` grows it over the appended segments
instead of producing a bundle that fails strict validation. CI proves this on the real
executable that same job built, then reads the result with Apple's own `otool` and
`codesign` — a tool this project did not write.

What is missing is the step before it: turning the rewritten modules into objects needs
`clang` and `ld64.lld` running on the phone. Nothing in this project is a compiler
toolchain, and an iOS app cannot exec one. Two ways forward, neither started:

- **A linker that runs on the device.** `ld64.lld` is C++; building it for arm64 iOS is
  possible but it is a large piece of software and it is not the only thing needed.
- **A fixed host executable, prepared at build time.** The host's own code is known when
  the app is built, so the only thing that has to be produced on the phone is the game's
  modules — which `MachOWriter` can already append as sections. This is the smaller
  problem, and it is the one worth trying first.

---

## 6. Stage 10: the IPA

`IPAPackager` and `ZipWriter` assemble `Payload/<App>.app` and write the archive.

**What goes in**, with the paths taken from `dm/ios/Sources/main.m` rather than a README:

| Path | Read by |
|---|---|
| `<App>/<App>` | iOS; must keep its execute bit |
| `<App>/Info.plist` | iOS; `CFBundleExecutable` must name the binary |
| `<App>/romfs.id` | `romfs_identity_report`; a *wrong* one fails the boot |
| `<App>/dm/` | `program_env`; the host's own tables |
| `<App>/msl/b-<chain>.img` | `hle_nvn.c`; the shader libraries |
| `<App>/pso` | `DM_PSO_BUNDLE`; optional |

**What never goes in:** `romfs.img`, `RomFS.img`, `archive.json`, `aoc/`, and any file
whose source *is* the game-data image whatever it is named. The host mounts the image from
`Documents`, so a copy in the bundle is never the one it reads; and the copy is the user's
game in a file that is easy to pass on.

**How it is verified:** the archive is written to `.part`, renamed, then read back through
its own central directory. The `Payload/` root, the `.app` folder, the executable's mode
(`& 0o111`), the property list and every file's recorded size against its source are
checked, and a failure removes the published archive rather than leaving one that looks
finished. Each file's bytes are also inflated and compared with the source in the tests,
which is what caught the writer's first draft streaming data and then writing the local
header over its start.

**Nothing here loads the archive.** The end record is found in the last 64 KB, the central
directory is read alone, and one entry's bytes are read from their own offset — so listing
an IPA costs its directory, not its size, and checking one file costs that file. The
deflater is a class rather than a struct for a related reason: a struct cannot declare a
deinitializer, so it could not have released the `compression_stream` that `stream()`
abandons whenever it decides a file is not worth compressing.

**What it does not do:** sign the bundle. Signing is the sideloader's step — CI does it
with `codesign` before zipping, and AltStore or SideStore signs on the way in.

### 6.1 The RomFS host-packaging gap, resolved

The audit on `flash/romfs-compatibility` found no defect in the image: the writer
satisfies every guard in the host's loader. The gap was packaging. SwitchForge wrote
`GameData/RomFS.img` with `archive.json` beside it, while the host reads
`Documents/romfs.img` and compares it against `<App>/romfs.id`. Both sides of that are now
named in one place (`RomFSIdentity`, `HostBundle`), the identity is written with the size
and index the host compares, and stage 10 refuses to carry the image at all.

A `romfs.id` that is present but does not match is `ROMFS_ID_DIFFERENT`, which is a boot
failure. So writing the file is only safe if it is right, which is why
`RomFSIdentityTests` checks the index against a hash computed independently of
`GameDataArchive`.

---

## 7. How this is tested

Every test below runs on a simulator in CI with no game, no key and no device.

| Test file | Proves |
|---|---|
| `ShaderPackageTests` | records split at the documented offsets; the key's rule; lookup by key; markers inside payloads; every refusal |
| `ShaderLibraryTests` | the image is `DMROMFS1` with 16-byte alignment and a trailing index; **the host's loader accepts it**; every loader refusal |
| `RomFSIdentityTests` | the identity's line shape, its FNV-1a 64 index against an independent computation, the parser's refusals, the app's paths |
| `IPAPackagingTests` | the archive's shape, every file's bytes out of it, the execute bit, the game data refused by name and by identity, the zip writer's own refusals |

Two of these deliberately do not trust the code they are testing:

- The fixtures are built byte by byte from the layouts, with literal offsets, not by
  calling the writer. A round trip proves self-consistency and nothing more.
- `HostImage` is a transcription of `romfs_image_open`, condition for condition, and
  shares no code with the writer. It is the only check that could catch a rule both
  sides got wrong.

---

## 8. What is left, in order

1. **The translator.** Stage 7c. Nothing downstream can produce a playable game without
   it, and it is the largest piece of work in the project.
2. **The scanners.** Stage 7a. Per-engine knowledge from `shader_split.py`; needed for
   any game to be split at all.
3. **The linker.** Stage 9. Either `ld64.lld` on the device or a host executable prepared
   at build time; the second is smaller and should be tried first.
4. **The chain version and the program tag**, which are decisions, not work.
5. **The real-device rerun** of `The King is Watching [0100F2B023A26000][v0].nsp` on a
   build newer than 70, which is still outstanding from before this branch.

Nothing in this list is claimed as done, and no stage in `BuildPipeline` reports a
`.done` for any of it.
