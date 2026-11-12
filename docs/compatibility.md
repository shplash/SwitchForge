# Compatibility

What this app can do today, per stage, and what it would take to move each one
forward. This is the document to read before believing any claim about the
project.

## The six things "works" can mean

They get confused constantly, so they are kept apart everywhere in this project:

| Term | Meaning |
|---|---|
| **In source** | The code is in this repository and the app is built from it |
| **Compiles** | CI compiles it for the device |
| **Unit-tested** | `App/Tests` exercises it with synthetic fixtures, in CI |
| **Reference-checked** | Its format rules were compared with an independent implementation |
| **Device-tested** | It ran on a physical iPhone |
| **Real-dump-tested** | It ran against an actual game dump, and its output was checked |

A stage is never called "works" on the strength of its source existing.

## Stages

| Stage | State | Reference | Device | Real dump |
|---|---|---|---|---|
| Read package headers (NSP, XCI, NSZ, XCZ, NUP) | **In source, unit-tested** | — | yes | no |
| Summarise `prod.keys` | **In source, unit-tested** | — | yes | no |
| Check keys against a package | **In source, unit-tested** | — | yes | no |
| Decrypt ExeFS (Program NCA section 0) | **In source, unit-tested** | hactool `nca.c` | yes | no |
| Decrypt RomFS (Program NCA section 1) | **In source, unit-tested** | hactool `nca.c`, `ivfc.h`, `romfs.c` | no | no |
| Merge a game update (BKTR) | Not built | — | — | — |
| Read an XCI game card image | Not built | — | — | — |
| Rewrite modules | Not built | — | — | — |
| Split and translate shaders | Not built | — | — | — |
| Compile MSL on device | **In source** (self-test program) | — | yes | n/a |
| Parse and validate a Mach-O | **In source, unit-tested** | Apple `loader.h`, upstream `loader.c` | no | n/a |
| Append a segment and rewrite load commands | Not built | — | — | — |
| Generate the app executable | Designed, not built | upstream `loader.c`, `gen_embed.py` | — | — |
| Package and sign the IPA | Not built | — | — | — |
| Split data archive | Not built | — | — | — |

### RomFS in detail

RomFS extraction is the newest stage, so its state is spelled out:

- **In source.** `RomFS.swift` walks the metadata; `IVFC.swift` verifies the
  integrity chain; `SectionReader.swift` decrypts on demand; `RomFSExtractor.swift`
  does the whole extraction.
- **Unit-tested.** `App/Tests/RomFSTests.swift` and
  `App/Tests/RomFSExtractorTests.swift`, against a synthetic NSP with a real IVFC
  chain and a real RomFS metadata tree, built by
  `App/Tests/Fixtures/SyntheticRomFS.swift`.
- **Reference-checked.** The layout rules were taken from hactool rather than from
  this project's own comments: `nca_process_ivfc_section` for the level chain,
  `nca_section_check_external_hash_table` with `full_block = 1` for the
  zero-padded final block, `romfs.c` for the directory and file walk and the
  `filepath_append` path rule, and `nca_section_fseek` for the XTS sector numbering
  and the CTR counter. hactool itself was not run: there is no Mac, PC or Linux
  machine in this project's loop.
- **Not device-tested.** It has not been run on an iPhone.
- **Not real-dump-tested.** No game dump was available. A synthetic fixture can
  agree with a mistaken reading of the format, which is why the reference check
  above matters and why this row stays "no".

What it does not do: merge an update. An update's RomFS is a BKTR patch, with a
relocation table and per-subsection counters, and it is refused by name rather
than half-read. So RomFS output today is the base game's data only.

## Games

No game has been built with this app, because the pipeline stops before the
executable can be generated. The games nxnative supports are listed in its own
[games table](https://github.com/seedds/nxnative/blob/main/dm/games/README.md);
this project has not verified any of them and will not claim otherwise until it
has produced an IPA for one.

The hardware nxnative targets is a useful floor to inherit: an **A17 Pro or
later iPhone**, or an **M1 or later iPad**, on **iOS 26 or later**. The reason is
the games' BC-compressed textures, which older GPUs cannot read. This app's
deployment target is iOS 16 because the app itself is harmless there, but a build
on older hardware would produce something the game cannot run on.

## What a stage has to do to count

- **Extraction.** The section decrypted, its own SHA-256 master hash matched the
  one in its FS header, every data block matched its entry in that hash table, the
  files were written, and each one was read back and compared. For RomFS the chain
  is IVFC's instead: the master hash covers level 0, and level *i* is covered by
  the hash table at level *i-1*. A decryption that produces bytes but fails any of
  those is reported as a failure, and nothing is published.
- **Metal.** A library came back, its functions were listed, a pipeline was built
  from the kernel, and the time was recorded.
- **Blocked** means the code returns a reason instead of an output. The build
  stops there rather than continuing to a stage that would read the missing
  output.

## Honest expectations

The remaining work is large but ordinary once the executable question is
answered: port three Python stages, build two NativeAOT binaries for ARM64 Linux,
write the on-device Metal cache, and write the packager. If it is answered badly,
the project's honest scope is a shader-compilation and inspection tool rather than
a build machine, and saying so early is better than shipping a button that never
finishes.
