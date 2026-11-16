# Roadmap: from extraction to an installable game

The order below is the order the work has to happen in, because each step's output
is the next step's input and because one step — writing the game's code into an
executable — decides whether the rest of the product can exist at all.

What is already true is in [compatibility.md](compatibility.md); this document is
about what is next and why it comes in that order.

## The gate: prove the executable can be written on the device

Nothing else matters if this fails, and no amount of shader work makes it work.
See [executable-generation.md](executable-generation.md) for the evidence and the
structural problem in full.

Steps 1–4 are done; step 5 is the one that decides the product.

1. ~~Build a template executable in CI with spare `sizeofcmds` room.~~ The writer
   instead measures the room the linker already left and refuses, with the numbers,
   when it is short. A real template only needs `-Wl,-headerpad_max_install_names`.
2. ~~Write, in Swift, the code that appends a segment at the end of the file and
   adds the load commands for it.~~ `MachOWriter` does this, and `MachO` parses and
   validates the result. Both are unit-tested, and CI runs them on the executable
   the same job built.
3. ~~Put a known byte sequence into a section, plus a second segment with `__img`.~~
   CI writes `53 57 46 4F 52 47 45` ("SWFORGE") into `__TEXT,__dmcode` — a section
   `ExecutableReservation.c` reserves at link time — and reads it back with Apple's
   `otool` so the proof does not rest on this project's own parser.
4. ~~Validate the rewritten executable.~~ Done, with `otool` and `codesign` as well
   as `MachO.validate`, plus a count of how many segments may execute.
5. **Open.** Sideload `SwitchForge-machotest.ipa`, confirm the app launches, and
   confirm `getsectiondata` returns exactly those bytes. Settings › Executable runs
   that check on the device and reports what it found.
6. ~~The naming question, which the writer has already answered one way.~~ Answered,
   and the answer changed. Upstream's `loader.c` looks up `__TEXT,__dm<name>x0`, and a
   section's `segname` must be the segment that holds it — so the game's code has to
   live under `__TEXT`. The writer used to give it a segment of its own instead and
   change the host's lookup, but `codesign --verify --strict` refused that twice, and
   `loader.c` says why: Apple allows an executable one segment with execute permission
   (ITMS-90999). It now reserves `__TEXT,__dmcode` at link time and writes into it,
   which adds no load command and keeps the one executable segment. The cost is a
   template as large as the reservation, once. Both routes are described in
   [executable-generation.md](executable-generation.md).

Only after step 5 passes is it worth doing any of the rest.

## Then, in order

**Module rewriting.** Port upstream's `patch_nso.py` and the game profile that
drives it. The output is the `*.patched.bin` and `*.fixups.tsv` that
`gen_embed.py` reads: `TEXT_END`, `PATCH_OFF`, `KEY_PAGE_OFF`, `FILE_IMAGE_LEN`
and `BACK_LEN`. Those numbers are exactly what the Mach-O writer needs, so this
step and the gate share a data model.

Its actual shape, measured from `dm/tools/patch_nso.py` at `0c07813` rather than
guessed: **2,069 lines** of Python over an ARM64 disassembler (Capstone 5, a C
library that does build for iOS), plus `nso.py` and `nso_asm.py` for the container
and its instruction encoders, plus a **per-game `patches.py`** that supplies the
build IDs, cuts and observation gates. It rewrites x18 and `tpidr_el0` accesses into
thread slots, turns `svc` and `cntpct_el0` into host gates, adds acquire/release
ordering to every exclusive access, rounds misaligned stack adjustments, and
patches spin loops. None of that is a mechanical translation: each rewrite is a rule
about what Apple's kernel does differently from Horizon, and every one of them was
found by a game failing.

So this stage is a port of a 2,000-line analyser **plus** a per-game data set, and
its output cannot be checked without a device running the result. It is the largest
single piece of work after the host itself, and it is why the gate comes first.

**Shader splitting.** Port `shader_split.py`. Its output is a shader table and the
GPU programs a game's NSO references.

**Shader translation.** Ryujinx's translator is a .NET NativeAOT binary
(`dmsh_xlate`) plus SPIRV-Cross. Neither exists for iOS, and both would have to be
built for ARM64 iOS or replaced. This is the largest unknown after the gate, and
it is deliberately last among the code steps because it is the one that could
change the product's shape without the gate mattering.

What upstream's own packing notes establish, and what it means here — read from
`docs/reference/packing.md` at commit `0c07813`, not inferred:

- Both tools that do real work on a game are **committed native executables**:
  `dm/gfx/tools/dmsh_xlate_bin/dmsh_xlate` and
  `dm/tools/nx_extract_bin/nx_extract`, built ahead of time with .NET NativeAOT,
  universal (arm64 and x86_64). They embed Ryujinx's shader library and LibHac,
  about 49,000 lines between them, and upstream ships them rather than rebuilding.
- An iOS app cannot `exec` them. There is no `fork`/`exec` of an unsigned binary
  from an app's container, so a native executable in the bundle is not a tool the
  app can run — it is only bytes.
- So they are not portable as binaries. Each has to become **a static library
  linked into the host**, which for the translator means .NET NativeAOT building
  for `ios-arm64` rather than for macOS, and for the extractor means LibHac running
  under .NET on iOS. That is a real path — NativeAOT supports iOS — but it is a
  build-engineering project of its own, and it needs .NET and Xcode on a build
  machine, which is CI, not the phone.
- The alternative is a Swift reimplementation of the parts a given game needs,
  which is strictly harder than the extraction this project has already written and
  would have to be redone per GPU generation.

The consequence for the product is worth stating plainly: **the on-device half of
the pipeline cannot include a general-purpose translator.** Either the translator
is linked in as a library built once by CI, or the app ships shaders that were
translated ahead of time — which would be game data derived on a build machine,
against the product requirement.

**Metal library generation and caching.** `MetalCompiler` already compiles MSL on
the device and reports how long it took. What is missing is compiling tens of
thousands of shaders without holding them all in memory, and a cache keyed by the
shader's own hash so a rebuild does not recompile them. Upstream's
`shader_cache.py` is the reference: it writes each entry in one transaction.

**Game-specific packaging.** Once the sections exist, this is ordinary: assemble
`Payload/<name>.app`, copy the template executable, write the game's sections into
it, verify the result with `MachO`, and zip. `Scripts/check-sources.sh` already
refuses a `.done` note for a stage that produced no output, which is what keeps
this stage honest.

## The separate data archive

A 15 GB game must not mean a 15 GB IPA. Upstream's `--romfs separate` exists for
exactly this, but its transfer step uses a Mac and `devicectl`, which the product
requirement forbids.

NX2Apple, a fork of the same upstream, has measured why the naive version fails and
what fixes it. Its numbers are the constraint rather than an opinion, so they are
recorded here:

- Tears of the Kingdom is 304,243 files / 15.9 GiB. Packed into one IPA with the
  game inside, it is 16.6 GB with 372,660 archive entries, and iOS refuses it with
  `PackageExtractionFailed`. One directory holds 75,941 files, and the ZIP64 central
  directory alone starts at 17.8 GB.
- The same game as an archive — one 28 MB index plus 126 shards of 200 MiB, source
  bytes verbatim — is 127 files, and the slim IPA without the game inside is 743 MB
  and installs.
- Copying 300,000 small files to a phone takes hours, because Files and Finder do a
  round trip per file, and costs about 1 GB of block overhead besides.

The shape that fits this app is therefore the same one, and upstream already ships
the format for it, so this project writes that format rather than inventing one:

- **Packing — built.** `GameDataArchive.write` takes a published RomFS extraction
  and writes one `RomFS.img` in nxnative's `DMROMFS1` layout: a 32-byte header, the
  files' bytes, then an index of 24-byte entries and a name pool. Each directory's
  children are consecutive entries sorted by name bytes, and directories are
  numbered breadth-first, so a path is a binary search per component and a listing
  is one contiguous run. The index is last, so a copy cut off part way is refused
  rather than mounted. Every file is hashed as it is copied, the whole image is read
  back and hashed again, and only then is it renamed into place with an
  `archive.json` beside it.
- **Reading — built, as far as the image.** `GameDataArchive.open` reads the header
  and the whole index, `Image.entry` walks a path by binary search, and
  `Image.stream` reads its bytes in 1 MiB pieces. What is missing is the host's
  filesystem layer that a game's file calls would land in; that belongs with the
  host, not with the image.
- **Reaching the phone without a Mac — not built.** The image is written inside the
  app's own `Documents`, which Files already reaches, so the transfer half is a
  matter of the import screen: pick an image in Files, verify it against its
  manifest, and record it against the game. The name matters and the two halves
  differ upstream: an extraction folder holds `RomFS.img` (which is what this stage
  writes), while the copy the iOS startup compares against the app's `romfs.id` is
  `Documents/romfs.img`. iOS's volume matches case-insensitively so one file serves
  both, but an import that has to work on a case-sensitive volume must land on the
  lower-case name.

Two consequences that reach back into earlier stages:

- **An update is a layer, not a second archive.** That fork does not merge BKTR
  itself: LibHac's `OpenFileSystemWithPatch` presents the base RomFS with the
  update's patches applied, and extraction then reads the merged tree. So the BKTR
  work this project is missing is a *virtual* filesystem over two sections rather
  than a rewrite of the data — the same conclusion hactool's relocation and
  subsection tables point at.
- **The memory entitlement is a build requirement.** Without
  `com.apple.developer.kernel.increased-memory-limit` a large game is killed by
  jetsam, and the entitlement has to be in the signature the sideloader keeps. That
  belongs in the packaging stage's own notes, not in a troubleshooting page.

Nothing of the image needs a Mac, and the packing half is written and tested against
synthetic extractions. What is left is the import screen and the host's read path. It
is written down because it changes what the packaging stage has to do, and because
doing it the other way round — putting the assets in the IPA first — would produce an
artifact that cannot be installed.

The design above is taken from that project's description of its archive; no code
from it has been copied, and its licence builds on upstream's MIT. Anything adopted
later will be recorded in [THIRD_PARTY_NOTICES.md](../THIRD_PARTY_NOTICES.md).

## What this project will not do

- Ship Apple's SDK, Apple's binaries, any game file, or any key.
- Ask the user for a Mac, a PC or a cloud service.
- Report a stage as done because its source exists.
