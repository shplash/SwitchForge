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

1. Build a template executable in CI from SwitchForge's own vendored host sources,
   with spare `sizeofcmds` room and spare `section_64` slots in `__TEXT`.
2. Write, in Swift, the code that appends a segment at the end of the file and adds
   the load commands for it. `MachO` already parses and validates the result; this
   is the writing half.
3. Put a known byte sequence — `53 57 46 4F 52 47 45`, "SWFORGE" — into a section
   named `__dmtestx0` under `__TEXT`, and a second segment `__DMTESTW` with an
   `__img` section.
4. Validate the rewritten executable with `MachO.validate` and
   `MachO.checkGameSectionLayout`, both of which already exist and are unit-tested.
5. Sideload it, confirm the app launches, and confirm `getsectiondata` returns
   exactly those bytes.
6. If `getsectiondata` cannot find a section in an appended segment, the host's
   lookup has to change: it matches segment names exactly, so it would need its own
   scan by section name. That is a small change in code this project builds.

Only after step 5 passes is it worth doing any of the rest.

## Then, in order

**Module rewriting.** Port upstream's `patch_nso.py` and the game profile that
drives it. The output is the `*.patched.bin` and `*.fixups.tsv` that
`gen_embed.py` reads: `TEXT_END`, `PATCH_OFF`, `KEY_PAGE_OFF`, `FILE_IMAGE_LEN`
and `BACK_LEN`. Those numbers are exactly what the Mach-O writer needs, so this
step and the gate share a data model.

**Shader splitting.** Port `shader_split.py`. Its output is a shader table and the
GPU programs a game's NSO references.

**Shader translation.** Ryujinx's translator is a .NET NativeAOT binary
(`dmsh_xlate`) plus SPIRV-Cross. Neither exists for iOS, and both would have to be
built for ARM64 iOS or replaced. This is the largest unknown after the gate, and
it is deliberately last among the code steps because it is the one that could
change the product's shape without the gate mattering.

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

The shape that fits this app:

- The extractor already produces a published RomFS folder with a manifest. A
  packing step turns that folder into **one archive file**: a header, the file
  data concatenated, and a footer index of path, offset, length and SHA-256.
- The archive goes to a folder the user can reach through Files, so it can be
  imported once and reused across rebuilds, and it is written the same way
  everything else is: to a temporary name, verified against the manifest, then
  renamed into place.
- The game's runtime reads the archive through a small filesystem layer: an index
  in memory (a few megabytes for a hundred thousand files) and `pread`-style reads
  for the data, which is what a RomFS read already is.
- The IPA then contains the executable, the shader library and the index — not the
  game's assets.

Nothing of this is built. It is written down here because it changes what the
packaging stage has to do, and because doing it the other way round — putting the
assets in the IPA first — would produce an artifact that cannot be installed.

## What this project will not do

- Ship Apple's SDK, Apple's binaries, any game file, or any key.
- Ask the user for a Mac, a PC or a cloud service.
- Report a stage as done because its source exists.
