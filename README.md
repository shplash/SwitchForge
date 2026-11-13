<h1 align="center">SwitchForge</h1>

<p align="center">
  Turn your own Nintendo Switch dumps into installable IPAs, on the iPhone itself
</p>

<p align="center">
  <a href="https://github.com/shplash/SwitchForge/stargazers">
    <img src="https://img.shields.io/github/stars/shplash/SwitchForge?style=for-the-badge&label=stars&color=729864">
  </a>

  <br>

  <a href="https://github.com/shplash/SwitchForge/releases/latest">
    <img src="https://img.shields.io/github/v/release/shplash/SwitchForge?style=for-the-badge&label=release&color=0A84FF">
  </a>

  <a href="https://github.com/shplash/SwitchForge/releases/latest">
    <img src="https://img.shields.io/badge/Download-IPA-0A84FF?style=for-the-badge">
  </a>

  <br>

  <a href="https://github.com/shplash/SwitchForge/issues">
    <img src="https://img.shields.io/github/issues/shplash/SwitchForge?style=for-the-badge&label=open%20issues&color=6E7681">
  </a>
</p>

<p align="center">
  If you find SwitchForge interesting, a GitHub star is always appreciated.
</p>

> **Status: research prototype.** Reading a package, checking keys against it,
> extracting ExeFS, extracting RomFS, writing the game-data image and compiling
> Metal on the device all run, and the first five have been run against one real
> game on a physical iPhone. Everything after that is blocked and says why. This
> app does not yet produce an IPA, and it will not pretend to. Read
> [Status](#status) before installing it.

## What it is

An iPhone and iPad app that is meant to take a Nintendo Switch game dump and
produce an unsigned IPA, using only the phone. No Mac, no PC, no build server, no
cloud conversion.

It builds on [nxnative](https://github.com/seedds/nxnative), which already
converts Switch games into iOS apps — but only from a Mac with Xcode, or from a
PC with a Linux runtime and Apple's Windows Metal compiler under Wine. SwitchForge
exists to ask whether the same pipeline can run with the phone as the build
machine, and to find out honestly where that stops.

Nothing from any game is in this repository, and the project is not affiliated
with Nintendo or Apple.

## Status

The extraction half of the pipeline has been run against a real game dump on a
physical iPhone: one title, *The King is Watching*, through reading the package,
checking keys, ExeFS, RomFS and the game-data image. Everything after the image
exists only as design and says why. Nothing has mounted that image in a host yet.

This project distinguishes six different things that "works" can mean, because
they are routinely confused:

| | Meaning |
|---|---|
| **In source** | The code is in this repository and the app is built from it |
| **Compiles** | CI compiles it for the device |
| **Unit-tested** | `App/Tests` exercises it with synthetic fixtures, in CI |
| **Reference-checked** | Its format rules were compared with an independent implementation (hactool) |
| **Device-tested** | A person ran it on a physical iPhone |
| **Real-dump-tested** | It ran against an actual game dump and its output was checked |

Build 70 on an iPhone16,1 (iOS 27.0.1) took
`The King is Watching [0100F2B023A26000][v0].nsp` through stages 1–5: all four NCA
headers decrypted; section 0's master SHA-256 and all 870 ExeFS data blocks matched
and six files were written and read back; section 1's six IVFC levels and 33,114
blocks verified, 37 files were extracted and every one read back; and a
541,403,418-byte `DMROMFS1` image was written and read back file by file.

| Stage | In source | Compiles | Unit-tested | Reference-checked | Device | Real dump |
|---|---|---|---|---|---|---|
| Read package headers | yes | yes | yes | — | yes | **yes**, one title |
| Check `prod.keys` against the package | yes | yes | yes | — | yes | **yes**, one title |
| Extract ExeFS | yes | yes | yes | hactool `nca.c` | yes | **yes**, one title |
| Extract RomFS | yes | yes | yes | hactool `nca.c`, `ivfc.h`, `romfs.c`; switchbrew; hacPack | **yes** | **yes**, one title |
| Write the game-data image | yes | yes | yes | upstream's `DMROMFS1` format and `dm/host/romfs_image.h` | **yes** | **yes**, one title |
| Mount the image in a host | no | — | — | — | — | — |
| Compile Metal on the device | yes | yes | no | — | yes | n/a |
| Rewrite a Mach-O (append sections) | yes | yes | yes | Apple `loader.h`, `otool` in CI | no | n/a |
| Find an appended section with `getsectiondata` | yes | yes | no | upstream `loader.c` | **no** | n/a |
| Everything after the archive | no | — | — | — | — | — |

The one real run is one title on one device. It says nothing about other games, an
update, an XCI or an NSZ, and it does not prove that nxnative can mount the image:
the image stage's output is checked against a transcription of the host's loader,
not against the loader itself.

What the code does today:

- **Reading game files.** Each package is identified by its own header — `PFS0`
  for NSP and NSZ, `HEAD` at 0x100 for XCI and XCZ, `NUP` for Switch 2
  containers — and its size is reported. A file whose header is not recognised is
  reported as unrecognised, never guessed at.
- **Reading a package's contents.** The `PFS0` entry table is parsed and every
  NCA header is decrypted with `header_key`, so the app reports each NCA's content
  type, title ID and master key revision rather than a file name.
- **Checking `prod.keys` against the game.** Only the key *names* are read and
  stored. The check that matters decrypts the NCA headers and confirms that the
  key area keys those headers name are present. Values are never stored, logged or
  exported.
- **Extracting ExeFS.** Section 0 of the Program NCA is decrypted and its modules
  written to the build folder. The result is not assumed at any step: the section's
  master hash has to match, then every data block has to match its own SHA-256 in
  the section's hash table, and only then is anything written — after which each
  file is read back and compared.
- **Extracting RomFS.** Section 1 holds the game's data. It is decrypted and
  verified the way that section actually verifies — its IVFC chain, where each
  level's data is covered by the hash table at the level above it and the final
  short block is hashed zero-padded — and then walked as a filesystem.
  - Nothing is written until the whole chain has passed.
  - Files go into a staging folder beside the published one, and the published
    folder is replaced only after every file has been read back, a manifest of
    paths, sizes and SHA-256 hashes has been written, and that manifest has been
    checked against itself. A failed or stopped run leaves a previous successful
    extraction exactly as it was, and a folder without a valid manifest is never
    read as finished.
  - Read-back hashes each file in 1 MiB pieces, so a multi-gigabyte file never
    enters memory.
  - An interrupted run resumes: a checkpoint in the staging folder records the
    source's identity and the hash of every file already written, so a later run
    re-checks those files and writes only the rest. The checkpoint holds no key
    material, only a *label* naming the key derivation that worked.
- **Writing the game-data image.** A 15 GB game must not mean a 15 GB IPA:
  packed whole, Tears of the Kingdom is 372,660 archive entries and iOS refuses it
  with `PackageExtractionFailed`, while copying 300,000 files through Files runs the
  phone's file service out of descriptors. The image stage turns a verified RomFS
  extraction into one indexed file — the `DMROMFS1` format nxnative's host already
  mounts, so a vendored host reads it unchanged. Paths are sorted per directory, so
  a file is found by binary search and a directory is one contiguous run; the index
  is written last, so a copy cut off part way is refused rather than mounted. Bytes
  are copied in 1 MiB pieces with every file hashed as it is written, the whole image
  is then read back and hashed again, and a manifest covering it is written before
  the folder is published by rename. A second run of the same extraction re-checks
  the image and rewrites nothing.
- **Compiling Metal on the device.** `MTLDevice.makeLibrary(source:options:)`
  compiles a small built-in MSL program, lists its functions and builds a compute
  pipeline from it, reporting the time in milliseconds.

What does not work, and why — the build stops at the first of these:

- **Merging a game update.** An update's RomFS is a BKTR patch layered over the
  base game, with its own relocation table and per-subsection counters. It is
  refused by name rather than half-read, so an update is never mistaken for the
  base game's data.
- **Module rewriting.** Upstream's rewriter, plus a per-game profile.
- **Shader splitting and translation.** Upstream's splitter, Ryujinx's
  translator and SPIRV-Cross.
- **Reading the image at run time.** The image stage writes the format and verifies
  it, and a `GameDataArchive.Image` finds a path by binary search and streams one
  file out of the image. What does not exist yet is the host's filesystem layer that
  answers a game's file calls from it, and the Files import screen that copies an
  image into the app. Both belong to the host, which is the next bullet.
- **Generating the app executable.** The design is a prebuilt host template built
  once by this project's own CI, with the game's sections appended to it on the
  phone — no linker, no SDK, nothing proprietary shipped. The half that does not
  need a compiler is built: `MachOWriter` appends a segment and its sections to an
  already-linked executable and rewrites the load commands, and CI runs it on the
  real app executable and reads the result back with Apple's `otool`, which agrees
  the sections are where the writer says. **The first layout did not survive the
  signer**: `codesign` accepted the rewritten bundle and `codesign --verify --deep
  --strict` then refused it, because the appended segments sat after `__LINKEDIT` and
  the signer's signature has to extend that segment to the end of the file. The
  writer now opens the gap before `__LINKEDIT` and moves it after them, patching every
  offset into it, and CI reports `valid on disk` and `satisfies its Designated
  Requirement` for the rewritten executable. What is still unproven is the device:
  iOS has never loaded one. See
  [docs/executable-generation.md](docs/executable-generation.md). The host
  itself is not vendored yet.
- **Packaging and signing the IPA.** Trivial once the executable works; pointless
  before.

The app's build screen lists every stage with its outcome, and a blocked stage
names the missing component. There is no progress bar that creeps towards an IPA
that will not be produced.

Every build also writes a **detailed log** as it runs — every offset, hash, key
label and refusal in the order it happened, streamed to
`Documents/SwitchForge/Builds/<build>/diagnostics.log` as it happens, so a build
that iOS kills mid-way still leaves everything up to that point. It is the file to
send when something fails: there is no debugger behind a phone build, and the
summary on the build screen is written for reading rather than for diagnosis.
Builds → a build → **Full diagnostics** shows it and shares it. It never contains a
key value. [docs/troubleshooting.md](docs/troubleshooting.md) lists what it holds.

## Install

1. Open the [latest release](https://github.com/shplash/SwitchForge/releases/latest)
   and download the IPA.
2. Install it with a sideloading tool that signs for your device.

Use:
- SideStore
- AltStore
- Feather
- LiveContainer
- Trollstar
- etc

## Requirements

- iOS 16 or newer
- An ARM64 device with Metal. A **physical iPhone**, not a simulator: the Metal
  compiler and the file access this app depends on are device features.
- Your own legally obtained game dump and your own `prod.keys`. This app never
  supplies them, and issues asking for them will be closed.

## How it is put together

```
App/Sources/
  Model/      library, storage, build orchestration
  Backend/    package inspection, key inspection, Metal compilation, the stages
  Views/      SwiftUI
docs/
  technical-research.md   what was inspected, measured and found
  architecture.md         how the stages fit together
  roadmap.md              the order the remaining work has to happen in
  toolchain.md            what an on-device build needs, and what is missing
  compatibility.md        per-stage state, and what "works" means here
  executable-generation.md  the one unproven design that decides the product
  romfs-image-compatibility.md  whether nxnative can mount the image this app writes
  handover.md             where the project actually stands, and the next action
  modshelf-conventions.md the release conventions this project follows
```
The UI talks to `BuildPipeline` and nothing else, so the execution backend can be
replaced without touching a screen. Every stage either produces its output or
reports why it cannot.

## Building

On a Mac with Xcode 16 or later and XcodeGen:

```sh
brew install xcodegen
xcodegen generate
open SwitchForge.xcodeproj
```

The Xcode project is generated from `project.yml` and never committed. The CI
builds it unsigned and packages an IPA, exactly as described in
[docs/modshelf-conventions.md](docs/modshelf-conventions.md).

## Notes & Licensing

Nintendo Switch is a trademark of Nintendo. SwitchForge is not made by, endorsed
by or affiliated with Nintendo. Apple, iPhone and iPad are trademarks of Apple
Inc. SwitchForge is not affiliated with Apple.

SwitchForge is licensed under [MIT](LICENSE) — the same licence as
[nxnative](https://github.com/seedds/nxnative), so code can move between the two
projects in either direction without asking anyone's permission.

It is designed to incorporate code from nxnative and, through it, work by Ryujinx
(MIT), LibHac (MIT), SPIRV-Cross (Apache-2.0) and others. None of that code is in
this repository yet; when it is, its notices will be recorded here and in
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

What MIT rules out is linking GPL code into the app. The GPL runtime backends that
were researched for the on-device toolchain (LinuxRunner, Kernarium, Henge) are
therefore not available, and the design does not need them: the executable route is
a prebuilt MIT host template, not a Linux runtime on the phone.

Apple's iPhoneOS SDK and Metal Developer Tools are Apple's, are not part of this
repository, and are not redistributed by it.

This project contains no games, no game files, no keys and no firmware. You must
supply files you dumped yourself from hardware and software you legally own.
