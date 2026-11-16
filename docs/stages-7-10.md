# Stages 7 to 10: shader translation, Metal libraries, linking and packaging

This is the architecture report for the second half of the conversion. It states what
upstream does, what this project implements, what it does not, and the interface stage 6
has to meet.

The rule behind all of it: **a stage reports an outcome it can back with an output.** A
stage that has only its scaffolding says so, in `BuildPipeline`, with the reason.

**Every claim in this document is one of six different kinds of evidence, and they are
never merged into one "working":**

| Level | What it means |
|---|---|
| **Designed** | written down, no code |
| **Implemented** | code exists |
| **Unit-tested** | a test in this repository passes on it, on synthetic fixtures |
| **CI-tested** | GitHub Actions compiles it and runs those tests |
| **Device-tested** | it ran on an iPhone or iPad, and the log says what it produced |
| **Dump-tested** | it ran on a real game's own files |

A stage can be implemented and unit-tested and still be useless. Nothing in stages 7 to 10
has been dump-tested, and only the Metal compiler has been device-tested.

## 0. Status

| Stage | What it does | Implemented | Unit-tested | Device-tested | Dump-tested |
|---|---|---|---|---|---|
| 6 | Rewrites the game's modules, supplies the game profile | another agent's; **not touched here** | — | — | — |
| 7a | Splits the game's shaders out of its binaries | **yes** (`ShaderSplitter`) | yes | no | no |
| 7b | Reads a split package | **yes** (`ShaderPackage`) | yes | no | no |
| 7c | Translates NVN to Metal | **no** | — | — | — |
| 8 | Compiles Metal, packs `b-<V>.img` | **yes** (`ShaderLibrary`; `MetalCompiler`) | yes | the compiler, not the packer | no |
| 9 | Links the rewritten modules into an executable | **partly** (`MachOWriter`, `EmbedPlanner`; `linkStage` written, never compiled) | the writer, yes; the stage, no | no | no |
| 10 | Writes the IPA | **yes** (`IPAPackager`, `ZipWriter`; `packageStage` written, never compiled) | yes | no | no |

In one sentence each:

- **7a now exists and 7c does not.** `ShaderSplitter` reads the three containers that cover
  most of what ships — the SDK's GLSLC output, NintendoWare's BNSH archives, and a bare
  control section paired with the code area beside it — and, because a game built on Unity or
  Unreal keeps its shaders inside that engine's archive, `EngineArchive` opens a Unity bundle
  (stored or LZ4) and an uncompressed Unreal pak and hands each entry to those readers. It
  writes the `BTCDBTCD` packages, `shader_map.tsv` and `shader_facts.tsv`. It has never been
  run on a dump. A CRI CPK and a Capcom PAK are recognised and **named** rather than read, and
  a compressed Unreal pak entry is refused by name, so a game whose shaders are in one of
  those says so instead of reporting that it has none.
- **7c is the wall.** NVN machine code to Metal Shading Language is what upstream does with
  `dmsh_xlate`, a committed .NET NativeAOT binary built from Ryujinx's shader compiler. An
  iOS app cannot exec another program, and that compiler is C#/.NET rather than anything
  this app can link, so the split output has no translator to hand it to.
- **8's packer is complete and its compiler is proven on the device**, but nothing has yet
  handed it MSL produced from a game's own shaders.
- **9 writes the game's code into a reserved section** — proven in CI on the executable that
  job built — and its `linkStage` has never been compiled.
- **10 produces a structurally valid, read-back-verified IPA** of whatever app it is given.
  It has never been given a converted game, because there is no converted game.

---

## 1. Where the stages sit

```
   stage 4/5            stage 6                stage 7
  ExeFS + RomFS  ──▶  rewritten modules  ──▶  shader packages + map
  (extracted)         + game profile            │
        │                                      ▼
        │                             stage 7c translation
        │                                      │  MSL + reflection
        │                                      ▼
        │                             stage 8 Metal compile + b-<V>.img
        │                                      │
        ▼                                      ▼
   Documents/romfs.img  ──────────────▶  stage 9 link: executable
   (+ romfs.id in the bundle)                     │
                                                  ▼
                                          stage 10 IPA
                                     Payload/<App>.app/
```

Two facts shape the design. The second one was wrong in the first draft of this document,
and both corrections matter more than the rest of it.

**1. Keeping the game's data out of the app is this project's rule, not the host's.**
`dm/ios/Sources/main.m` accepts a bundled `<App>/romfs.img` — that is nxnative's default
build, `DM_COPY_ROMFS=YES` — and it matches `Documents/romfs.img` in **any letter case**
(`romfs_document_images` uses `caseInsensitiveCompare:`), which is why the NSP script's
`RomFS.img` is found. What it does *not* read is an image in a **subfolder**, and
`GameData/RomFS.img` — where SwitchForge used to write it — is exactly that. SwitchForge
still refuses to put the image in the app, because a 15 GB image makes an IPA no phone can
install and because it would copy the user's own game into a file that is trivial to pass
on. The reason is the product's; the host would have read it.

**2. Nothing here can `exec` a program, but that does not make upstream's tools
unavailable.** An iOS app cannot launch another process. That rules out *running*
`shader_split.py`, the `dmsh_xlate` binary, `clang` or `ld64.lld` as programs. It does not
rule out linking their **functionality** into the app as a library, and for the shader
translator the source is in the repository this work is based on. Section 3.4 works
through what that would actually take.

---

## 2. The stage-6 interface

Stage 6 is the module rewriter (`patch_nso.py` plus a game profile: build IDs, cuts,
hooks). It is owned by another agent and is not modified here. What stages 7 to 10 need
from it is a small, explicit contract, because it is the seam where two people's work
meets. **Nothing in this section is implemented on the stage-6 side; it is what stages 7
to 10 need, stated so the stage-6 agent can build to it or reject it.**

### 2.1 What stage 7a needs

Stage 7a scans the game's own binaries for NVN shader programs. It does not need rewritten
code; it needs the **original** modules and the profile:

| Input | From | Why |
|---|---|---|
| The ExeFS modules as extracted | stage 4 | the scanner walks them for shader blobs |
| `main`'s NSO, named as the ExeFS entry names it | stage 4 | engine identification is by build ID |
| The game profile: build ID → engine, and the scanner's entry point | stage 6 | `shader_split.py` picks a scanner per engine |

`shader_split.py`'s own usage line is the authority:

```
shader_split.py <RomFS dir> <ExeFS main> <output package dir> <output map> <output answer table>
                [<output pair table> [<pipeline pair table>]] [<DLC RomFS dirs>]
```

So the profile is a *table*, not code, and the interface is: **per build ID, the engine
name and where the scanner starts.** Anything more specific is stage 7's business.

**With an update, both versions are inputs**: `shader_split.py` takes RomFS and `main` as
comma-separated lists (base game first) and outputs the union of both. That is the one
place where stage 6's view of an update and stage 7's meet, and it is a *list of paths*,
not a merged filesystem.

### 2.2 What stage 9 needs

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

**So the interface stage 6 owes stage 9 is a list of `(tag, name, payload, writable)` plus
the NRO table bytes, and nothing else.** Stage 9 does not parse the payload; it appends
it. That is what makes the seam cheap: a change to the rewriter cannot break the linker,
and a change to the section layout cannot break the rewriter.

### 2.3 What stage 8 and stage 10 need

| Input | Needed by | Why |
|---|---|---|
| The shader chain version `V` | 8 and 10 | both must agree: 8 names `b-<V>.img`, 10 places it |
| The app's name | 10 | folder and executable are one name, and `Info.plist`'s `CFBundleExecutable` must equal it |
| The program tag, or none | 8 and 10 | a multi-program app uses `msl/p<N>/` and `dm/p<N>/` |
| The game-data image and its title/version/build | 10 | to write `romfs.id` beside the app |

### 2.4 Unresolved decisions — the stage-6 agent's to make

These are not mine to make, and each one changes something downstream. They are listed
with what each answer would cost, so the choice is informed rather than guessed.

1. **The chain version `V` is not a free choice, and this project should not invent one.**
   `dmsh_chain.py` computes it as the first 12 hex digits of a SHA-256 over the chain's own
   tool sources and translation options, writes it into `dm/gfx/nvn/dmsh_chain.h` as
   `DMSH_CHAIN`, and the host **loads only** `<msl>/b-<V>/`. A build that invents its own
   version produces a library the host never opens. So the decision is not "what should
   `V` be" but "does SwitchForge compute `V` from the same sources, or vendor the value?"
   — and if it computes it, the chain's sources have to be in this repository.
   `ShaderLibrary.isChainVersion` states the shape (12 lower-case hex digits) and does not
   pretend to know the value.
2. **The program tag.** A multi-program app needs `DM_EMBED_TAG` and `msl/p<N>/`
   (`HostBundle.shaderFolderPath(program:)`), and its tables at `dm/p<N>/`
   (`HostBundle.hostFolderPath(program:)`). A single-program app needs neither, and `""`
   must mean "no tag" rather than "a tag that is empty".
3. **Whether rewritten modules are still NSO containers.** Stage 9 appends bytes and does
   not care. `loader.c` does care: it reads them at run time. If stage 6 flattens them,
   that is stage 6's contract with the host, not stage 9's.
4. **Where stage 6 publishes its output.** Stages 9 and 10 find their inputs by the build
   job's folder: `Builds/<jobID>/extract/ExeFS`, `extract/RomFS`, `data/GameData`. The
   rewrite belongs beside them as `Builds/<jobID>/rewrite/`, and the shader work as
   `Builds/<jobID>/shaders/`. This is a convention, not an enforced interface, and it is
   the cheapest thing to agree on now rather than later.

---

## 3. Stage 7: splitting and translating shaders

The four things this stage name covers are separate, and conflating them is how a reader
concludes the stage works when it does not:

| | What it is | State |
|---|---|---|
| **splitting** | finding the shader programs in the game's binaries | not ported |
| **package reading** | parsing the `BTCDBTCD` container the split writes | built and tested |
| **translation** | NVN machine code → SPIR-V → MSL | not built; feasible routes analysed below |
| **Metal compilation** | MSL → `metallib` | `MetalCompiler`, device-proven |

### 3.1 The container, which is built

`ShaderPackage` reads and indexes the format `shader_split.py` writes. That line is the
authority, quoted from the script:

```python
rec = bytearray(b'BTCDBTCD' + bytes.fromhex(key) + bytes(0x28))
struct.pack_into('<2I', rec, 0x28, len(ctl), len(code))
rec += code + ctl
```

so the layout is:

```
record   'BTCDBTCD' + header to 0x38 + the code area + the control section
+0x08    the key, 8 bytes
+0x28    the control section's length, little-endian u32
+0x2c    the code area's length, little-endian u32
```

A package is one file per stage and source group, `<stage>_<group>.bin`, holding one
record per key. Four properties are load-bearing and each has a test:

- **A record is found by its key, never by its index.** `dmsh_build.py` refuses a package
  whose records do not carry the map's keys, so a package from a different split stops the
  build instead of translating a neighbour's bytes (upstream issue #1841).
  `ShaderPackage.record(at:key:index:)` is the only lookup.
- **The key is `sha256(min(0x880, control length) bytes of the control section + the code
  area)[:16]`.** Many shaders share a control section and differ only in their code, so a
  key taken from the control section alone would select the wrong library.
- **A record's payload can contain the marker.** Shader machine code is arbitrary bytes.
  The scan skips a candidate that falls inside a record it has already accepted, because
  otherwise one coincidence of eight bytes would make a whole package unreadable.
- **The lengths come from the header, not from the next marker**, so a record whose header
  disagrees with the file is reported rather than silently swallowing its neighbour.

The index is built in bounded chunks with seven bytes carried across each boundary, so a
4.25 GB package (Pokopia's `ps_rdb.bin` has 105,118 records) is never read whole.

### 3.2 `shader_map.tsv`, now read from the code that writes it

An earlier version of this document called the columns provisional and accepted only the
two-letter stage codes. **Both were wrong, and the parser would have refused every real
map.** `shader_split.py` writes:

```python
f.write('package\tindex\tstage\tdm_ctl_sha16\tsource\n')
for r in rows: f.write('\t'.join(map(str, r)) + '\n')
```

with each row built as `rows.append((name, len(recs[name]), STAGE_NAME[st], key, where))`
and `STAGE_NAME = {'vs': 'vertex', 'hs': 'hull', 'ds': 'domain', 'gs': 'geometry',
'ps': 'pixel', 'cs': 'compute', 'ts': 'task', 'ms': 'mesh'}`, whose comment is
`# shader_map.tsv column 3`.

So, one-based:

| Column | Meaning |
|---|---|
| 1 | the package file the record is in, `<stage>_<group>.bin` |
| 2 | the record's index within that package, 0-based — informational, because a record is found by its key |
| 3 | the stage, as `STAGE_NAME` spells it: `vertex`, `pixel`, `compute`, … |
| 4 | the key, `dm_ctl_sha16`, 16 hex digits |
| 5 | where the key first appeared in the game's files |

Two consequences, both now handled and both tested: the **column-header line is not a
comment**, so a reader that only skipped `#` would read it as a row; and column 3 holds the
**long** word, so a reader that knew only the codes would reject every row.

`ts` and `ms` are accepted: they are in `STAGE_NAME` but not in `shader_split.py`'s package
list, so a map naming one has no package to match — refusing the row would be a claim about
upstream this project cannot support. A word outside the set is still refused, which is
what catches a mangled line.

### 3.3 The extraction half is not ported

`shader_split.py` is 3,540 lines across roughly two dozen engines. Each engine's scanner
knows where that engine keeps its shader programs in the binary. This is not a format that
can be inferred from a sample; it is per-engine knowledge, and reimplementing it without
the source in front of us would produce something that looks right on one game and
silently finds nothing on the next.

So stage 7's first half is **not built**, and `BuildPipeline.splitStage` says so with that
reason rather than reporting a success it cannot back.

### 3.4 The translation half: what would actually be needed

The first version of this document said translation "cannot run here at all". That was too
strong, and this section replaces it with what the repository actually contains.

**Upstream's chain is two tools, not one:**

| Step | Tool | What it is | Source available? |
|---|---|---|---|
| NVN Maxwell machine code → SPIR-V | `dmsh_xlate` | a C# program, `dm/gfx/tools/dmsh_xlate/Program.cs` (302 lines), published with `PublishAot` for macOS | **yes**: `dm/third_party/ryujinx` vendors `Ryujinx.Graphics.Shader`, `Ryujinx.Common` and `Spv.Generator` as source |
| SPIR-V → MSL | `spirv-cross` | Khronos' C++ translator, a pinned universal binary in `dm/gfx/tools/spirv_cross_bin` | **yes**, from upstream KhronosGroup/SPIRV-Cross |

Neither is a black box. What the app cannot do is **run the macOS executable**, which is
only how upstream ships the result. The options, with the evidence for each:

**Option A — build the translator as an iOS library and call it in-process.**
The translator is ordinary C# targeting `net10.0` with no platform-specific references:
`dmsh_xlate.csproj` has `TargetFramework net10.0`, `PublishAot`, `AllowUnsafeBlocks`, and
two `ProjectReference`s. .NET NativeAOT can publish a **static library** for
`net10.0-ios`, and such a library links into an iOS app and is callable through a plain C
ABI. What that needs, concretely:

- an iOS-workload .NET SDK on the build machine, and a small C-ABI shim
  (`translate(job_json, code_bytes) -> spv_bytes`) instead of `Main`'s file-in/file-out;
- the three `EmbeddedResource` GLSL helpers to keep working under NativeAOT — they are read
  through `Assembly.GetManifestResourceStream`, which NativeAOT supports;
- a scan for iOS-hostile code. The one hit in `Ryujinx.Common` is
  `AppDomain.CurrentDomain.GetAssemblies()` in `EmbeddedResources.ResolveManifestPath`,
  reached only for an `"Assembly/path"`-style name; the shader helper lookups use the
  single-name overload, so it is not on the path — but that is the kind of thing to prove
  rather than assume;
- **licences are compatible**: Ryujinx is MIT, SPIRV-Cross is Apache-2.0, this project is
  MIT. Nothing here is blocked by licensing.

**Option B — build SPIRV-Cross for iOS and link it.** It is portable C++ with no platform
dependency beyond the standard library, and its job is textual: SPIR-V in, MSL out. This
half is the easier of the two and is independent of A.

**Option C — port the translator's output stage only.** Not sensible: the SPIR-V backend
*is* the translator, and reimplementing it means reimplementing Ryujinx's shader IR.

**What still blocks either option, and it is not iOS:**

1. **`dmsh_xlate` needs the game profile's answer table** (`shader_facts.tsv`) to answer the
   translator's queries — texture types, image formats, fragment output types, compute
   thread-group size. Without it, `Program.cs` falls back to defaults, and its own comments
   record what that costs (a 3D image typed 2D is "a binding Metal does not define").
   Stage 7a produces that table; stage 7a is not ported. **So the translator cannot be
   exercised on a real game before the splitter exists, whichever route is taken.**
2. **Nothing in this project builds or ships a .NET or C++ toolchain for iOS.** Both
   options need a build step outside the app, which is allowed (GitHub Actions may build
   SwitchForge) but does not exist yet.
3. **Effort is not small.** Option A is a build-system project plus an ABI shim plus a
   correctness hunt; Option B is a port of a large C++ codebase. Neither is started, and
   neither is a rewrite of the translator from scratch — which is the option that would be
   genuinely unreasonable.

**The honest summary:** translation is not *impossible* on iOS; it is *unbuilt*. It has two
plausible routes whose sources are in hand, and it is blocked behind stage 7a rather than
behind the platform. The one thing that is definitely true is that upstream's shipped
artefact cannot be run as a program.

---

## 4. Stage 8: the Metal library

`ShaderLibrary` writes `b-<V>.img`, the one file the host mounts and reads in place through
`dm/gfx/nvn/msl_image.h`. It is the `DMROMFS1` layout — the same one the game-data image
uses — with one flat folder of files:

```
<key>_b.metallib    the compiled library, named for the shader key
<key>_bp.metallib   a pulling vertex library (shader_lib.py PULLING)
<key>_b.json        the replay reflection dmsh_build.py writes
*.tsv               the tables
```

with each file's data aligned to `ALIGN = 16`, because Metal is handed a pointer into the
mapped file.

**What an app carries, and what it does not.** `shader_lib.py`'s `APP_SUFFIXES` is
`('.metallib', '.json', '.tsv')`; `APP_LEAVE_OUT` is `('_b_build.json',)`, the build's own
report, which is a `.json` and must still be left out; and `PULLING` is `_bp.metallib`, a
pulling vertex library whose name a reader that knew only `_b.metallib` would reject. All
three are handled and each has a test.

**The chain version is not this project's to choose.** `dmsh_chain.py` computes `V` as the
first 12 hex digits of a SHA-256 over the chain's own tool sources and the translation
options, writes it into `dm/gfx/nvn/dmsh_chain.h` as `DMSH_CHAIN`, and the host loads only
`<msl>/b-<V>/`. `ShaderLibrary.write(files:chain:output:)` takes `V` as a parameter and
does not invent one.

**The libraries are not the whole app.** `main.m` sets `DM_NVN_SHMAP` from
`<App>/dm/shader_map.tsv`, so a build that packs `msl/` and not `dm/shader_map.tsv` gives
the host a path to nothing. `HostBundle.shaderMapPath(program:)` names it.

Three checks, and the third is the one that matters:

1. The writer reads its own image back and compares every file byte for byte, and only
   then renames `.part` into place.
2. `ShaderLibrary.read` enforces the host's rules — one flat root run, children in name
   order, names the loader accepts, every file inside the data region.
3. **`HostImage`, the transcription of `romfs_image_open`, is run over the writer's
   output.** The writer and the reader were built from the same one-page description of
   `DMROMFS1`, so a round trip through both would pass even if both had the same rule
   wrong. That is exactly how the NCA counter bug shipped in `85f3c84`.

**What check 3 is not.** It is a transcription in Swift, not the C loader. It proves the
image satisfies the rules as this project read them; it does not prove that the real
`romfs_image_open` accepts the file, and it does not prove the host's shader reader
(`msl_image.h`) can map a library out of it. Those are device questions, and they have not
been asked.

Metal compilation itself is `MetalCompiler`, which runs on the device and is exercised by
the `metal` stage's self-test. What is missing between "MSL source" and `b-<V>.img` is not
the compiler; it is the MSL.

---

## 5. Stage 9: linking

`MachOWriter` writes the game's bytes into `__TEXT,__dmcode`, a section the linker
reserves at build time (`App/Sources/Backend/MachO/ExecutableReservation.c`), on an
executable that is already linked. **It adds no load command and moves no byte**, so
the executable keeps the one segment with execute permission Apple allows, and the
only command that changes is `LC_CODE_SIGNATURE`, which is removed because the pages
it described have just been overwritten. **CI proves this on the real executable that
same job built**, then reads the result with Apple's own `otool` and `codesign` — tools
this project did not write. That is the strongest evidence in this document for any
stage from 7 to 10.

An earlier version of this section described appending a second executable segment and
moving `__LINKEDIT` to keep it last. That route was measured and abandoned:
`codesign --verify --strict` refused the signed result twice — once with a virtual gap
above `__LINKEDIT`, once with the ranges packed tight — and neither explanation the
project offered survived. **The cause of that refusal was never established**, and this
document does not offer a third one. The in-place route removes the shape rather than
explaining the failure.

What is missing is the step before it: turning the rewritten modules into objects needs
`clang` and `ld64.lld`. Two ways forward, neither started:

- **A linker that runs on the device.** `ld64.lld` is C++; building it for arm64 iOS is
  possible but it is a large piece of software and it is not the only thing needed.
- **A fixed host executable, prepared at build time.** The host's own code is known when
  the app is built, so the only thing that has to be produced on the phone is the game's
  bytes — which `MachOWriter` can already write into the reserved section. This is the
  smaller problem, and it is the one worth trying first.

**What is proven and what is not.** Proven, in CI, on build 109 (job `133456897192`):
the rewrite leaves 5 segments and 46 load commands unchanged, exactly one segment may
execute and it is `__TEXT`, the marker `53 57 46 4F 52 47 45` is at the offset `otool`
reports for `__dmcode`, and `codesign --verify --deep --strict` returns `valid on disk`
and `satisfies its Designated Requirement`. Not proven: that iOS **loads** such a
bundle, and that `getsectiondata` returns the bytes at run time. The
`SwitchForge-machotest.ipa` that would answer both is built by that job and **never
sideloaded**.

---

## 6. Stage 10: the IPA

`IPAPackager` and `ZipWriter` assemble `Payload/<App>.app` and write the archive.

**What goes in**, with the paths taken from `dm/ios/Sources/main.m` rather than a README:

| Path | Read by |
|---|---|
| `<App>/<App>` | iOS; must keep its execute bit |
| `<App>/Info.plist` | iOS; `CFBundleExecutable` must name the binary |
| `<App>/romfs.id` | `romfs_identity_report`; a *wrong* one fails the boot |
| `<App>/dm/shader_map.tsv` | `DM_NVN_SHMAP`; the shader table |
| `<App>/dm/` | `DM_APP_DM`; the host's own tables |
| `<App>/dm/font/` | `DM_FONT_DIR`; the shared-font stand-ins |
| `<App>/msl/b-<V>.img` | `DM_MSL_DIR`; the shader libraries |
| `<App>/pso` | `DM_PSO_BUNDLE`, if present; optional |

**What never goes in:** `romfs.img`, `RomFS.img`, `archive.json`, `aoc/`, and any file
whose source *is* the game-data image whatever it is named. As section 1 says, this is
SwitchForge's rule and not the host's: the host would read a bundled image. The reasons
are that the archive would be far larger than a phone can install, and that it would copy
the user's game into a file that is easy to hand on.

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

**A structurally valid IPA is not a game that runs.** Everything above is a statement about
a zip. Whether the app inside it boots, mounts a game and draws anything depends on stages
6, 7 and 9, none of which produces a converted game yet.

### 6.1 The RomFS host-packaging gap

The audit on `flash/romfs-compatibility` found no defect in the image: the writer
satisfies every guard in the host's loader. The gap was **where the file went**. SwitchForge
wrote `GameData/RomFS.img` with `archive.json` beside it; the host reads
`Documents/romfs.img` (any letter case) or a bundled `<App>/romfs.img`, and compares it
against `<App>/romfs.id`.

What this branch does about it:

- `RomFSIdentity` writes the identity line in the exact shape `romfs_id_text` writes, and
  the index is the FNV-1a 64 `romfs_identity.h` computes — over the 32-byte header and the
  whole index, never the file data, which is why the check is cheap on a 14 GB image.
- `HostBundle` names every path the host looks at, each with the environment variable it
  becomes, and the two errors this project made about that lookup are written down.
- `IPAPackager` refuses to carry the game data at all, with the product reason rather than
  a false claim about the host.

**What is still missing, and it is not in stages 7 to 10:** nothing yet *moves* the image to
`Documents/romfs.img`. `GameDataArchive.write` publishes it under the build job's folder;
getting it into the app's `Documents` — or handing it to the user to copy — is a step in
`BuildPipeline` and the UI that does not exist. Until it does, a built app would boot to
"game files not found".

---

## 7. How this is tested

Every test below runs on a simulator in CI with no game, no key and no device.

| Test file | Proves |
|---|---|
| `ShaderPackageTests` | records split at the documented offsets; the key's rule; lookup by key; markers inside payloads; the map's real format (header row, long stage words, all five columns); every refusal |
| `ShaderLibraryTests` | the image is `DMROMFS1` with 16-byte alignment and a trailing index; the host's loader transcription accepts it; pulling libraries and `APP_LEAVE_OUT`; the chain version's shape; every loader refusal |
| `RomFSIdentityTests` | the identity's line shape, its FNV-1a 64 index against an independent computation, the parser's refusals, the host's paths including `dm/shader_map.tsv` |
| `IPAPackagingTests` | the archive's shape, every file's bytes out of it, the execute bit, the game data refused by name and by identity, the zip writer's own refusals |

Two of these deliberately do not trust the code they are testing:

- The fixtures are built byte by byte from the layouts, with literal offsets, not by
  calling the writer. A round trip proves self-consistency and nothing more.
- `HostImage` is a transcription of `romfs_image_open`, condition for condition, and
  shares no code with the writer.

**What these tests cannot prove, and do not claim:** that the real C loader accepts the
image; that the host's shader reader maps a library out of it; that iOS loads a rewritten
executable; that a game runs.

---

## 8. Evidence from real builds

Kept separate from everything above, because it is a different kind of evidence.

**Build 70, on *The King is Watching* `[0100F2B023A26000][v0].nsp`** — device-tested and
dump-tested:

- NCA decryption: the Program NCA's header and section 0 decrypted.
- ExeFS extraction: 870 data blocks verified, six files written and read back.
- IVFC: the header's `MaxLayers` read as 7 (the master hash plus six hashed levels), all
  six levels verified, 33,114 blocks.
- RomFS extraction: 37 files, every one read back.
- The game-data image: 541,403,418 bytes, 42 entries, read back and verified.

**Core Keeper, two NSPs (base game and update)** — dump-tested, and a failure worth
recording exactly:

- Both package headers parsed.
- Eight NCA headers decrypted.
- ExeFS extraction succeeded, with 1,271 verified data blocks.
- **RomFS extraction failed**: neither attempted title-key derivation reproduced the IVFC
  master hash.

That last line is an unresolved **multi-package key-selection** problem. It is *not*
evidence that the base game's ExeFS extraction is broken — that succeeded in the same run
— and it is *not* evidence that update merging works. The update was detected and its
headers read; nothing was merged, and `BuildPipeline` still says so.

Earlier failures in this project's history (the CTR counter bug in `85f3c84`, the IVFC
field misread, the Mach-O strict-validation failure) are recorded in
[handover.md](handover.md) and marked as superseded where they are.

---

## 9. What is left, in order

1. **The splitter.** Stage 7a. Nothing downstream can be exercised on a real game without
   it: not the translator, not the library, not the identity.
2. **The translator.** Stage 7c. Section 3.4 sets out the two routes and what each needs.
3. **The linker.** Stage 9. Either `ld64.lld` on the device or a host executable prepared
   at build time; the second is smaller and should be tried first.
4. **Moving the image to `Documents`** (section 6.1), without which a built app boots to
   "game files not found".
5. **The chain version and the program tag**, which are decisions, not work.
6. **The real-device rerun** of *The King is Watching* on a build newer than 70, and the
   first sideload of `SwitchForge-machotest.ipa`, which is the gate for stage 9.

Nothing in this list is claimed as done, and no stage in `BuildPipeline` reports a `.done`
for any of it.
