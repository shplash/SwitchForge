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

> **Status: research prototype.** Four stages work end to end on synthetic
> content. The rest say exactly what they are missing, and the build stops there.
> This app does not yet produce an IPA, and it will not pretend to. Read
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

None of the stages below has been run against a real game dump yet: no dump and no
`prod.keys` were available while they were written. What follows is what the code
does, and where it cannot prove a result it reports the obstacle instead of
success.

What works today, on a physical iPhone:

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
  file is read back and compared. The stage's note names the key derivation and
  cipher that worked, and reports those steps separately, so a verified master hash
  is never presented as verified files.
- **Extracting RomFS.** Section 1 holds the game's data. It is decrypted and
  verified the way that section actually verifies — its IVFC chain, where each
  level's data is covered by the hash table at the level above it and the final
  short block is hashed zero-padded — and then walked as a filesystem. Every file
  is streamed out in bounded pieces, written to a temporary name and renamed only
  when complete, then read back and compared. Nothing is held in memory: a game's
  RomFS can be tens of gigabytes.
- **Compiling Metal on the device.** `MTLDevice.makeLibrary(source:options:)`
  compiles a small built-in MSL program, lists its functions and builds a compute
  pipeline from it, reporting the time in milliseconds.

What does not work, and why — the build stops at the first of these:

- **Merging a game update.** An update's RomFS is a BKTR patch layered over the
  base game, with its own relocation table and per-subsection counters. It is
  refused by name rather than half-read.
- **Module rewriting.** Upstream's rewriter, plus a per-game profile.
- **Shader splitting and translation.** Upstream's splitter, Ryujinx's
  translator and SPIRV-Cross.
- **Generating the app executable.** The design is a prebuilt host template
  built once by this project's own CI, with the game's sections appended to it on
  the phone as a new Mach-O segment — no linker, no SDK, nothing proprietary
  shipped. It is not built yet. This is written up in
  [docs/executable-generation.md](docs/executable-generation.md).
- **Packaging and signing the IPA.** Trivial once the executable works; pointless
  before.

The app's build screen lists every stage with its outcome, and a blocked stage
names the missing component. There is no progress bar that creeps towards an IPA
that will not be produced.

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
  toolchain.md            what an on-device build needs, and what is missing
  compatibility.md        per-stage state, and what "works" means here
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

SwitchForge is licensed under [GPL-3.0](LICENSE).

It is designed to incorporate code from [nxnative](https://github.com/seedds/nxnative)
(MIT) and, through it, work by Ryujinx (MIT), LibHac (MIT), SPIRV-Cross
(Apache-2.0) and others. None of that code is in this repository yet; when it is,
its notices will be recorded here and in
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

Apple's iPhoneOS SDK and Metal Developer Tools are Apple's, are not part of this
repository, and are not redistributed by it.

This project contains no games, no game files, no keys and no firmware. You must
supply files you dumped yourself from hardware and software you legally own.
