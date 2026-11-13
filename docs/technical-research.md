# Technical research: can an iPhone convert a Switch dump into an IPA by itself?

This document records what was actually inspected, what was measured, and what
follows from it. Every claim names the file it came from. Where something was not
verified, it says so instead of assuming.

The research repositories were cloned side by side with this project and are not
part of it:

| Repository | What it is | Licence |
|---|---|---|
| [seedds/nxnative](https://github.com/seedds/nxnative) | The conversion pipeline this project targets | MIT |
| [zenvyzenshiro/NXNativeWindows](https://github.com/zenvyzenshiro/NXNativeWindows) | A fork with a Mac-free Windows/Linux build path | MIT |
| [mxhm11cr/LinuxRunner](https://github.com/mxhm11cr/LinuxRunner) | iSH-derived ARM64 Linux userspace runtime for iOS | GPL-3.0 |
| [imxieyi/Kernarium](https://github.com/imxieyi/Kernarium) | User-mode Linux kernel on iOS | GPL-2.0-or-later |
| [Leviidev/Henge](https://github.com/Leviidev/Henge) | arm64 macOS VM for iOS | GPL-2.0-or-later |

## 1. What nxnative actually does

nxnative is not an emulator. The game's own ARM64 code runs natively on the
Apple chip, and its NVN graphics calls are reimplemented on Metal. The build
therefore produces a *per-game iOS application*: the game's rewritten modules,
its shader libraries and its data all become part of that app.

`dm/ios/tools/build_ipa.sh` is the authoritative description of what a per-game
build contains. Reading it end to end gives the shape of the problem:

- `dm/tools/patch_nso.py` rewrites the game's NSO modules into `.patched.bin`
  plus `*.fixups.tsv`, `*.gates.tsv`, `*.cuts.tsv` and `*.obs.tsv` tables.
- `dm/ios/tools/gen_embed.py` turns those into an assembly file (`Gen/embed.S`)
  that the host executable is linked with, so the game's code becomes Mach-O
  sections of the app binary.
- `dm/gfx/tools/dmsh_build.py` splits and translates every shader to MSL and
  compiles it into Metal libraries, one library per shader variant, packed into
  `msl/b-<chain>.img`.
- The app's identity is per game: display name and version come from the game's
  `control.nacp`, the bundle ID is `org.nxnative.<title id>`, and the icon comes
  from the game's own control data (`build_ipa.sh`, lines 12–17 and 166–177).
- The shader tables (`shader_map.tsv`, `pso_manifest.tsv`, `c1_full.tsv`,
  `shader_pairs.tsv`) and the launcher's settings (`launcher.json`) are copied
  into the bundle as generated resources.
- `tools/pack_ipa.py` assembles `Payload/DmIOS.app` and zips it.

Two consequences matter here:

1. **A generic app cannot host an arbitrary game.** The game's code is not a data
   file the host loads; it is linked into the executable. Everything in the
   bundle — name, bundle ID, tables, libraries — is derived from the one game.
2. **The build ends in a linker.** Upstream calls `xcodebuild`; the Windows/Linux
   port calls `clang -target arm64-apple-ios … -isysroot iPhoneOS.sdk` and
   `ld64.lld` (`win/build_app.py`, summarised in its README's step table).

### Does the running game need JIT?

No, and this is important good news. `dm/host/hle_jit.c` line 8 states it
plainly: *"On the Mac the code memory is a MAP_JIT mapping … iOS runs no code
made at run time: there GenerateCode is served from a capture (below)."* The
game's own code is static code inside the app binary, so no
`dynamic-codesigning` entitlement and no JIT injection is needed to *run* a
converted game. The only runtime code generation in the whole system is
`nn::jit` (used by a handful of games such as Super Mario 3D All-Stars), and
upstream replaces it with a captured image.

## 2. The Metal question, answered from the source

The premise worth testing was: *nxnative needs Apple's offline Metal compiler, so
an iPhone can never do it — unless `MTLDevice.makeLibrary(source:options:)` can
stand in.* The answer from the source is more interesting than a plain yes or no.

### 2.1 Runtime MSL compilation demonstrably works in a plain iOS app

nxnative used to do exactly this. `docs/reference/shaders.md`, section "The
host's own shaders compiled from source at run time", records that the host
compiled its own MSL (clears, copies, present, index conversion, geometry
packing, deswizzle, the GL clear quad) with `newLibraryWithSource:` on device.
The recorded cost is about **50 ms per library on an iPhone**, on the submitting
thread, and Apple's performance HUD complained about it. `dm/gfx/tools/host_msl.py`
then moved those shaders to build-time compilation purely to remove that stall;
its own comment confirms `MTL4Compiler`'s `newLibraryWithDescriptor:` with a
source calls the device's `newLibraryWithSource:` underneath, so Metal 4 does not
escape the cost.

So: **`makeLibrary(source:options:)` works on a physical iPhone.** This project's
`App/Sources/Backend/MetalCompiler.swift` implements it and reports the measured
time and the library's functions. What has *not* been measured yet is how it
behaves on a real *translated game shader*, which is a much larger and stranger
input than the host's own small programs.

### 2.2 The flags that cannot be reproduced

`dmsh_build.py` lines 58–79 give the exact compile line and the reason for each
flag. Comparing them with `MTLCompileOptions`:

| Flag | Why nxnative needs it | Available through `MTLCompileOptions`? |
|---|---|---|
| `-fpreserve-invariance` | A depth pre-pass and the G-buffer must compute identical vertex positions; without it Super Mario Odyssey's Cap Kingdom ground broke into 32×32 blocks | **Yes** — `preserveInvariance` |
| `-O1` | `-O2` folds repeated tests into switches and overflows Apple's control-flow ID budget (Odyssey's `alRenderMaterialUber`: 25 minutes and 17.3 MB of GPU code at `-O2`, 31 s and 1.3 MB at `-O1`) | **No.** No optimisation-level knob. This is a real performance risk, not a correctness one. |
| `-fwrapv` | SPIR-V and the Switch's GPUs wrap on signed overflow; MSL treats it as undefined. Ocarina of Time's mesh shader `35785cddc971290c` sign-extends a packed field and, without the flag, reads the wrong light-probe texels | **No.** No equivalent option exists. |
| `-fbracket-depth=1024` | The front end stops at 256 nested brackets; two Ocarina compute shaders (3.5 MB of MSL each) nest 259 deep | **No.** |
| `-fmetal-math-mode=relaxed` (iOS builds) | The iPhone GPU compiler must not assume NaN/Inf behaviour | **Yes** on iOS 18+ — `mathMode`; `fastMathEnabled` before that |
| `--msl-version 20300` and the spirv-cross options | Fixed target language version and argument-buffer style | **Yes** — `languageVersion`, and the spirv-cross side is unchanged |

How serious is `-fwrapv`? Measured in `docs/reference/shaders.md`, section
"Signed integer overflow in translated shaders": of a 1,000-shader sample compiled
to LLVM IR, **12 came out identical, 746 differed only in `nsw`/`nuw`/`inbounds`
flags, and 242 had other changes.** The GPU-visible failure is concrete and
narrow: one mesh shader in one game produced wrong ambient lighting. That makes
`-fwrapv` a *correctness* flag that some games depend on, and runtime compilation
without it will silently reproduce that bug for those shaders.

How serious is `-fbracket-depth`? Two shaders out of Ocarina of Time's tens of
thousands. Their failure mode at runtime is a clean compile error, which is
survivable — the shader is reported as uncompiled rather than producing wrong
pixels.

### 2.3 Can a compiled library be cached between launches?

This needed verifying rather than assuming, and the answer is a qualified yes
with an important correction.

`MTLBinaryArchive` **cannot** store an arbitrary `MTLLibrary`. Apple's
documentation (checked directly) lists only
`addComputePipelineFunctions`, `addRenderPipelineFunctions`,
`addTileRenderPipelineFunctions`, `addFunction(descriptor:library:)`,
`addMeshRenderPipelineFunctions` and `addLibrary(descriptor:)` — and that last
one takes an `MTLStitchedLibraryDescriptor`, not a library you already compiled.
There is no "serialise this library" member. What a serialised archive contains
is pipeline descriptors plus **Metal IR**, and Apple's own article says *"Metal
may invalidate binaries when upgrading a device's operating system, and shaders
recompile from the Metal IR in the archive."* Making an archive portable to other
GPUs requires `metal-tt` on a Mac.

The API that *does* persist a compiled library is **`MTLDynamicLibrary`**
(iOS 14+): compile with `MTLCompileOptions.libraryType = .dynamic` and an
`installName`, then `MTLDevice.makeDynamicLibrary(library:)` and
`serialize(to:)`. Apple documents the caveat: the written file holds the compiled
code **for the device the app is running on**.

So the caching design that is actually available is:

1. Compile MSL once per shader variant on device.
2. Persist each library as a `MTLDynamicLibrary` file (device-specific), keyed by
   the shader's key and the compiler identity.
3. Optionally build `MTLBinaryArchive`s of the pipeline states, accepting that
   they may be invalidated by an OS update.
4. Treat any cache miss as "compile again", never as an error.

nxnative already does the equivalent offline: `dm/tools/shader_lib.py` packs one
shader variant's library, reflection and source into a flat image
(`b-<chain>.img`) read in place, and `dm/tools/shader_cache.py` keeps the compile
cache in one SQLite file. Those are the right *shapes* for the on-device version.

### 2.4 The other questions, answered briefly

- **Multiple entry points:** yes. One MSL file may declare many functions;
  `MTLLibrary.functionNames` lists them, which this project's compiler already
  reads.
- **Function constants:** supported at runtime, but at *function* creation
  (`newFunctionWithName:constantValues:error:`), not at library compilation. That
  is the same place nxnative specialises them, so nothing is lost.
- **Lazy compilation:** yes, and it is the natural design — compile a shader the
  first time a pipeline needs it. Upstream's offline build exists to avoid that
  stall, not because it is impossible.
- **Extremely large shader files:** the 3.5 MB Ocarina compute shaders are the
  known worst case and they hit the bracket-depth limit. File size itself is not
  documented as a limit; this has not been tested here.
- **Termination mid-preparation:** the cache must be crash-safe. Upstream's answer
  is instructive — `shader_cache.py` writes each shader's entry in one SQLite
  transaction, *"so a stop leaves all of it or none"*. The on-device equivalent
  should do the same rather than write loose files.

### 2.5 Conclusion for the Metal stage

Runtime compilation is viable and removes the Wine and Windows-Metal dependency
entirely, at three costs:

1. Roughly 50 ms per library on device, paid lazily; a game with 10,000 shader
   variants would spend minutes to tens of minutes compiling, spread across
   play.
2. Two compile flags that matter (`-fwrapv`, `-fbracket-depth`) cannot be
   expressed, so a small number of games will be wrong or fail on specific
   shaders. This must be detected and reported per shader, never hidden.
3. A cache that is per-device and invalidated by OS updates.

This is a *tractable* problem, unlike the next one.

## 3. The blocker that stops the project: linking on the device

Producing an IPA requires a Mach-O executable containing the host and the game's
rewritten modules. On a Mac that is `xcodebuild`; on Linux it is
`clang -target arm64-apple-ios26.0 -isysroot iPhoneOS.sdk` plus `ld64.lld`
(`win/LINUX.md`, step 3 and `win/build_app.py`).

On an iPhone:

- **There is no linker in the OS.** iOS ships no `ld`, no `clang`, no SDK.
- **Apple's iPhoneOS SDK cannot be redistributed.** `win/LINUX.md` and the
  Windows README both tell the user to download Xcode and extract the SDK
  themselves, under Apple's Xcode and Apple SDKs Agreement. This project must not
  bundle it, and shipping a tool that automates that extraction is a licensing
  question that has not been settled.
- **The app cannot rewrite its own executable.** Even with a linker, a running
  app cannot replace its own Mach-O image and be re-signed; installation is the
  sideloader's job.

Everything downstream — packaging `Payload/`, ad-hoc signing with
`com.apple.developer.kernel.increased-memory-limit` (as `build_ipa.sh` lines
223–236 do), zipping — is trivial *once an executable exists*. The executable is
the whole difficulty.

### 3.1 Is a Linux userspace runtime the way through?

Both candidates are worth taking seriously, and both were inspected.

**LinuxRunner** is derived from iSH: it interprets ARM64 Linux userspace
instructions (with an optional JIT) and implements Linux syscalls itself. It runs
Debian, Arch, Fedora, Kali, Alpine and an experimental SteamOS, with `apt` and
`pacman`, and it runs real developer tools — VS Code, Firefox, Blender, FreeCAD.
So the *userspace* half of the problem is credible: Python, a package manager and
a large C++ program all run.

**Kernarium** goes further: it compiles mainline user-mode Linux to native ARM64
and links it into the app, then emulates only userspace. It runs Docker, Wine and
a whole Android system.

What neither gives you is the thing that is missing. A Linux userspace runs Linux
*ELF* tools. It does not contain a Mach-O linker and it does not contain Apple's
SDK. You would still have to supply both. And the LLVM toolchain would then be
running under instruction emulation — `clang` is one of the largest C++ programs
in existence, and `win/LINUX.md` records that upstream's Linux build spends most
of its time in the Metal compiler and the shader stage even on a 12-thread x86
laptop.

There is a genuinely interesting detail in `win/LINUX.md` worth recording: LLVM's
**Linux ARM64** release tarballs contain `clang` and `ld64.lld`, and `ld64.lld`
emits Mach-O on any host. So the *tool* side of a cross-link is theoretically
available for ARM64 Linux. The missing pieces are the SDK and the runtime to
execute the toolchain. **This has not been tested here.** It is the single most
valuable next experiment, and it is written up as such in
`docs/toolchain.md`.

**Henge** is rejected for this project. It runs a real macOS by emulating arm64
with its own JIT (`README.md`: "iOS gives apps no hypervisor, so Henge runs the
Mac's arm64 code through its own JIT"). It requires JIT — StikDebug, TrollStore or
a jailbreak — needs about 43 GB of storage for macOS, and is GPL-2.0-or-later.
Using it would mean asking every user for a JIT-enabled install and a 43 GB
download, to reach a toolchain. That is a worse product than a native path, and
its own README is explicit that it is emulation and therefore slower.

### 3.2 What the honest conclusion is

| Stage | Feasible on device? | Evidence |
|---|---|---|
| Read NSP/XCI/NSZ/XCZ headers | **Yes, done** | `PackageInspector.swift`, verified against the PFS0/XCI/HEAD/NUP magics upstream reads |
| Parse and check prod.keys | **Yes, done** | `KeyFileInspector.swift`; upstream's check is `nx_extract --keys` |
| Decrypt NCAs, extract ExeFS/RomFS | **Yes, in source and unit-tested** | A native Swift reader (`App/Sources/Backend/Package/`). ExeFS is proven by the section's own SHA-256 master hash; RomFS by its IVFC chain, verified level by level against hactool's rules. Neither has run against a real dump |
| Merge a game update (BKTR) | Not built | Needs the relocation and subsection tables and a per-subsection counter |
| Rewrite modules | Not built | Needs `patch_nso.py` and a game profile |
| Split and translate shaders | **Half built** | Reading a split package (`BTCDBTCD` records, indexed by key) and packing `b-<V>.img` are in source and unit-tested. Producing a package needs `shader_split.py`'s per-engine scanners; translating needs Ryujinx's translator and SPIRV-Cross, whose sources are in hand, and which an iOS app cannot *exec* — see [stages-7-10.md](stages-7-10.md) §3.4 for the routes that would link them in |
| Compile MSL on device | **Yes, done** | `MetalCompiler.swift`; nxnative's own history proves the API works |
| Parse and validate a Mach-O | **Yes, in source and unit-tested** | `App/Sources/Backend/MachO/MachO.swift`, against Apple's `loader.h` and upstream's `loader.c` |
| Write the game's sections into the executable | **Blocked, unproven** | See [executable-generation.md](executable-generation.md): the structure can be checked, but only a device can say whether iOS loads it |
| Write `romfs.id`, the identity the host compares | **Yes, in source and unit-tested** | `RomFSIdentity.swift`; the index is FNV-1a 64 over the image's header and index, as `romfs_identity.h` computes it |
| Pack and sign the IPA | **Packaging built; signing is the sideloader's** | `IPAPackager.swift` writes `Payload/<App>.app` and reads it back, and refuses to carry the game's data. CI signs with `codesign` before zipping |

The project's honest position: **six of eight stages are reachable, and the
seventh — linking — is the one that decides whether the product can exist.** It
is not a matter of effort; it is a missing component that Apple does not ship and
licensing that forbids shipping. Any claim of a working IPA before that is
resolved would be false, which is why the app's stages report blockers instead of
progress.

### 3.3 Extracting on the device without LibHac

The first plan for extraction was to build upstream's `nx_extract` — a .NET
NativeAOT binary around LibHac — for ARM64 and run it inside LinuxRunner. It is
not needed. Reading an NCA is AES and a handful of little-endian fields, both of
which the device already provides through CommonCrypto and CryptoKit, so
`App/Sources/Backend/Package/` is a native Swift reader that adds no dependency.
What it had to get right, and where each fact came from:

| Fact | Source | How the code protects itself |
|---|---|---|
| The first 0xC00 bytes are AES-XTS with `header_key`, 0x200-byte sectors, and the sector written into bytes 8…15 of the tweak block | switchbrew, NCA § Encryption; hactool `aes.c` (`get_tweak`) | `AESXTS.tweakBlock(sector:)` is the one place that layout is decided, and IEEE 1619 known-answer vectors check it rather than this project's own encryptor |
| The key area at +0x300 is 0x40 bytes: four 16-byte entries, decrypted with AES-ECB | hactool `nca.c` (`decrypted_keys[4][0x10]`) | An XTS section uses entries 0+1, a CTR section entry 2 |
| A rights-ID NCA's section key comes from the ticket's title key, decrypted with `titlekek_<rev>` | hactool `nca.c`; switchbrew, Ticket | The ticket is found by matching the 16-byte rights ID, so no signature-length table has to be trusted |
| A CTR section's counter is the FS header's 8 bytes at +0x140 over the block's offset **within the NCA** in 16-byte blocks | hactool `nca_section_fseek` / `nca_update_ctr` | `ncaBaseOffset` is a required argument; a section before its NCA is refused. (This row first said "absolute offset in the file", which is what failed on a device.) |
| A PartitionFS section carries a SHA-256 master hash over its hash table | switchbrew, NCA § HierarchicalSha256Data; hactool `nca_section_check_external_hash_table` | **This is the proof**: no wrong key, cipher, counter or tweak can reproduce it |

That last row is what keeps the stage honest. The app does not report "extracted"
because a decryption produced bytes; it reports it because the section's own hash
matched, and the note names the derivation that produced the match. Where more than
one derivation is plausible — the title key or the key area, either titlekek
revision — all of them are offered as candidates and the hash picks
the winner, rather than the code committing to a guess that cannot be tested in this
repository.

A master hash is not the end of it, and the first version of this code treated it as
if it were. The master hash covers the section's **hash table**; the hash table is
what covers the files, one SHA-256 per data block. hactool checks those separately
(`nca_section_check_hash_table`), and so does this project now: every block is
verified against its entry, a hash table too short for the data is rejected, every
offset is bounds-checked with overflow-reporting arithmetic, and nothing is written
until all of that passes. The files are then read back and compared. The stage
reports each step on its own line, so "master hash verified" is never shown as "the
files are correct".

### 3.4 The next stage: RomFS, and why it is a separate job

RomFS (section 1 of a Program NCA) is a different filesystem, and several of its
rules differ from the PartitionFS path. The ones that matter most corrupt output
silently if they are assumed rather than checked:

| Fact | Source | Consequence |
|---|---|---|
| A RomFS section's HashData is an IVFC header (magic "IVFC"), not HierarchicalSha256Data | switchbrew, NCA § IntegrityMetaInfo; hactool `nca_process_ivfc_section` | The section starts with a hash table, and the RomFS header sits at the **last** IVFC level's offset, not at 0 |
| IVFC has several levels; level 0's hash table is covered by the master hash, and level *i*'s hash table is level *i-1*'s data | hactool, same function | The levels have to be checked in order; passing level 0 alone proves nothing about the data |
| The final partial block is **zero-padded to a full block before hashing** | hactool passes `full_block = 1` for IVFC and `0` for PFS0 | Reusing the PFS0 rule would fail the last block of every RomFS |
| The RomFS header gives directory, file and data offsets, and both metadata tables are read whole | `romfs_hdr_t`; `nca_process_ivfc_section` | A 26 GB image needs the metadata cached and the file data streamed |
| An update's RomFS is not stored whole: it is a BKTR patch table over the base game's data | switchbrew, NCA § RomFS Patching; hactool `nca_process_bktr_section` | An update cannot be extracted alone; it needs the base game's section as well |
| Each BKTR subsection carries its own CTR value, so the counter restarts per subsection | switchbrew, NCA § RomFS Patching; hactool `nca_update_bktr_ctr` | That is what section crypto type 4 (AesCtrEx) means; one running counter decrypts to noise |

The order of work is therefore: unpatched base-game RomFS first — IVFC levels, then
the header, then the metadata tables, then the file data — with BKTR layering as a
separate step afterwards. They are not the same job, and combining them would make
a failure in either impossible to attribute.

The base-game half is now written and unit-tested: `IVFC.swift` verifies the
chain, `RomFS.swift` walks the metadata, and `RomFSExtractor.swift` streams the
files out into a staging folder, reads every one back in bounded pieces, writes a
self-checking manifest and only then publishes. The BKTR half is not started: an
update's RomFS is still refused by name, so nothing treats an update as the base
game's data.

## 4. Performance and device realities

Measured facts from the sources, to replace guesses:

- A first Mac build takes **30–60 minutes** and needs about **twice the game's
  size plus 10 GB** of disk (`nxnative` README).
- On a 12-thread x86 laptop the Linux port spent **1 h 46 min in the shader
  stage** alone for Arceus (12,782 shaders at 90–250 a minute), and **7 minutes**
  packing a 4 GB IPA (`win/LINUX.md`).
- Shader counts are large: 27,288 for Kirby and the Forgotten Land, 68,962 for
  Metroid Prime Remastered, 259,989 for Metroid Prime 4.
- A RomFS image can be 26 GB (Ocarina of Time), and a shader library 2.1 GB.
- iOS suspends apps; upstream's own iOS work is built around that, and
  `romfs_image.py` exists partly because a 304,000-file transfer fails on device.

Any on-device build is therefore a foreground, resumable, stage-cached operation
with hard disk-space preconditions. That is what this app's stage model is for.

## 5. What was not verified

Recorded so nobody mistakes silence for success:

- **Superseded in part.** When this document was written, no game dump, no
  `prod.keys` and no physical device were available, so nothing in it was measured on
  an iPhone. A device and one dump have since been used: the extraction half of the
  pipeline (package, keys, ExeFS, RomFS, image) has run on an iPhone 16,1 against
  *The King is Watching*, and the results are in
  [compatibility.md](compatibility.md) and [handover.md](handover.md). Everything
  below this point remains unmeasured, and every timing quoted here is upstream's,
  from its own documentation.
- Runtime compilation of a *real translated game shader* has not been attempted.
  Only the built-in self-test has run through this app's compiler.
- Whether LLVM's ARM64 Linux `clang` and `ld64.lld` can be made to work inside
  LinuxRunner or Kernarium is untested. It is the next experiment.
- `MTLDynamicLibrary` caching across launches is documented by Apple but not yet
  exercised by this project.
- The `-fwrapv` exposure has been characterised per shader by upstream, not
  quantified per game here.
