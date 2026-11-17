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
| **Unit-tested** | `App/Tests` exercises it with synthetic fixtures |
| **CI-tested** | Both of the above: GitHub Actions compiled it and ran those tests on that commit |
| **Reference-checked** | Its format rules were compared with an independent implementation |
| **Device-tested** | It ran on a physical iPhone |
| **Real-dump-tested** | It ran against an actual game dump, and its output was checked |

A stage is never called "works" on the strength of its source existing. Being in source,
unit-tested and CI-tested says nothing about whether a game has been through it.

## Stages

| Stage | State | Reference | Device | Real dump |
|---|---|---|---|---|
| Read package headers (NSP, XCI, NSZ, XCZ, NUP) | **In source, unit-tested** | — | yes | **yes** — one title |
| Summarise `prod.keys` | **In source, unit-tested** | — | yes | **yes** — one title |
| Check keys against a package | **In source, unit-tested** | — | yes | **yes** — one title |
| Decrypt ExeFS (Program NCA section 0) | **In source, unit-tested**; **real-dump-tested** | hactool `nca.c` | yes | **yes** — one dump, one device (see below) |
| Decrypt RomFS (Program NCA section 1) | **In source, unit-tested**; **real-dump-tested** — six IVFC levels, 33,114 blocks, 37 files (see below) | hactool `nca.c`, `ivfc.h`, `romfs.c`; switchbrew `IntegrityMetaInfo`; hacPack `nca.c` | **yes** | **yes** — one dump, one device |
| Write the game-data image (`DMROMFS1`) | **In source, unit-tested**; **written and read back on a device**; its output is checked against a transcription of nxnative's own loader | upstream `dm/tools/romfs_image.py`, `dm/host/romfs_image.h` | **yes** | **yes** — 541,403,418 bytes |
| Mount the image in a host | Not built | `dm/host/romfs_image.h`, `romfs_identity.h` | no | no |
| Read a game-data image at run time | **In source, unit-tested** (the reader only) | upstream `romfs_image.py`, `romfs_image.h` | no | n/a |
| Merge a game update (BKTR) | Not built | — | — | — |
| Read an XCI game card image | Not built | — | — | — |
| Read a game module (NSO): its segments, hashes and build ID | **In source, unit-tested** | upstream `dm/tools/nso.py`; Atmosphère `ldr_process_creation.cpp` | no | no |
| Rewrite modules | **In source, unit-tested, CI-tested**; it ran on a real dump on a device and wrote three modules, but the sites it counts need a host | upstream `patch_nso.py` (for the instruction classes) | **yes** | **yes** — Balatro, three modules |
| Split shaders out of a game's files | **In source, unit-tested**; **never run on a dump** | upstream `shader_split.py` (control section, GLSLC, BNSH); the Unity bundle and Unreal pak formats for the engine archives | no | no |
| Translate NVN to MSL | **Not built** | upstream `dmsh_xlate`, a committed .NET binary built from Ryujinx's shader compiler | — | — |
| Pack a shader library `b-<V>.img` | **In source, unit-tested** | upstream `shader_lib.py` | no | n/a |
| Compile MSL on device | **In source** (self-test program) | — | yes | n/a |
| Parse and validate a Mach-O | **In source, unit-tested** | Apple `loader.h`, upstream `loader.c` | n/a | n/a |
| Append a segment and rewrite load commands | **In source, unit-tested**, and run on a real executable in CI | Apple `loader.h`, `otool` | no | n/a |
| Write into a section reserved inside `__TEXT` | **In source, unit-tested**; the route that replaces the append above | upstream `loader.c` (ITMS-90999), `gen_embed.py` | no | n/a |
| `getsectiondata` finds an appended section | Built, on a separate test IPA | upstream `loader.c` | **no — needs one sideloaded run** | n/a |
| Generate the app executable | **In source, unit-tested, CI-tested**; it ran on a real dump on a device and stopped at the first refusal, below | upstream `loader.c`, `gen_embed.py` | **yes** — build 145, Balatro | **no** — it produced no executable |
| Write `romfs.id`, the host's identity file | **In source, unit-tested** | upstream `dm/host/romfs_identity.h` | no | n/a |
| Package the IPA | **In source, unit-tested, CI-tested** (of SwitchForge itself; never of a converted game) | upstream `dm/ios/tools/pack_ipa.py` | no | n/a |
| Sign the IPA | Not built here — CI signs SwitchForge with `codesign`; a sideloader signs a game's | — | — | — |

### The game-data image in detail

The image stage is the one stage whose output is checked against another project's
reader rather than only this project's own.

- **In source.** `GameDataArchive.swift` writes the image, reads it back, hashes it,
  and keeps `archive.json` beside it.
- **Unit-tested.** `App/Tests/GameDataArchiveTests.swift` covers the format, the
  manifest, cancellation, atomic publication and a dozen damaged-index cases.
- **Reference-checked, and cross-checked.** `App/Tests/HostImageCompatibilityTests.swift`
  carries a transcription of nxnative's `romfs_image_open` — every guard, in the C's
  order — and runs it over the writer's output. That is the only test here that could
  catch a rule both this writer and this reader got wrong in the same way, which is
  exactly what the NCA counter bug was. See
  [romfs-image-compatibility.md](romfs-image-compatibility.md).
- **Written and read back on a device.** Build 70 produced a 541,403,418-byte image
  from the real extraction — 37 files, 42 index entries, 1,805-byte index — read every
  file out of it in 1 MiB pieces and matched its SHA-256. That proves the writer
  produces and re-reads its own output on the phone.
- **Not proven: a host mounting it.** Nothing has yet mounted one, and the host's own
  C loader has never been compiled against a SwitchForge image — the claim rests on a
  transcription of that loader's guards, not on running it.
- **The packaging gap, in the host's own terms.** `main.m` finds the image through
  `romfs_locate`: `Documents/romfs.img` **in any letter case**, `Documents/romfs` as a
  folder, or a bundled `<App>/romfs.img` (nxnative's default `DM_COPY_ROMFS=YES` build).
  It does not look in a subfolder, and `GameData/RomFS.img` — where this project wrote it —
  is a subfolder. `romfs.id` can now be written (`RomFSIdentity`) and every path is named
  in `HostBundle`, but **nothing yet moves the image to `Documents/romfs.img`**, so a built
  app would still boot to "game files not found". See
  [stages-7-10.md](stages-7-10.md) §6.1.

### ExeFS on a real dump

Two real runs exist. The first was app 0.1.0 (69), iPhone16,1, iOS 27.0.1,
*The King is Watching* `[0100F2B023A26000][v0].nsp`, Program NCA at package offset
`0xB90`, master key revision 15, rights ID present. Section 0 decrypted with the
ticket's title key (`titlekek_15`) under AES-CTR with the NCA-relative counter; the
section's master SHA-256 matched; all 870 ExeFS data blocks matched their hashes; six
files (57 MB) were written and each passed read-back. Build 70 of the same app then
carried the same run on through RomFS and the image, so the two halves are one
continuous session against one dump.

The second was *Balatro* `[0100CD801CE5E000][v0]` on the same device: six ExeFS files,
26.1 MB, master hash matched, 798 data blocks matched, every file read back; then a
200-file, 60.2 MB RomFS over six IVFC levels and 3,687 blocks, and a
60,191,636-byte image verified file by file. That run is also where the log defects
below were found — see "What the diagnostics report was missing".

That is real-dump evidence for two titles on one device. It says nothing about other
titles, XCI, NSZ or updates.

### What the diagnostics report was missing

The report a user attaches to a bug report is built from the events file. Six extracted
ExeFS files were named only in the screen's log, which the report does not carry — so
the artifact could not say *which modules* were extracted, which is the input the
rewrite stage needs. Every such line now has its own `Diagnostics` call beside it, and
the ExeFS file list, the key file's summary and the "… and N more" line all reach the
file.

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

  The struct offsets were then re-checked against hactool's own headers, field by
  field, because a synthetic fixture agrees with whatever it was built to match:

  | Claim in this project | hactool's header | Verdict |
  |---|---|---|
  | The FS-specific superblock starts at `+0x8` of the FS header | `nca_fs_header_t`: `_0x0`, `_0x1`, `partition_type`, `fs_type`, `crypt_type`, `_0x5[3]`, then the union | confirmed: 1+1+1+1+1+3 = 8 |
  | `partition_type == 0` and `fs_type == 3` mean a RomFS section | `PARTITION_ROMFS = 0`, `FS_TYPE_ROMFS = 3` | confirmed |
  | The IVFC header is `0xE0` bytes, master hash at `0xC0`, six level headers at `0x10` of `0x18` | `ivfc_hdr_t` (`level_headers[IVFC_MAX_LEVEL = 6]`, `_0xA0[0x20]`, `master_hash[0x20]`); switchbrew `IntegrityMetaInfo` (`Levels` is `0x90` = 6 × `0x18`, `SignatureSalt` at `0x94` of the info block = `0xA0`) | confirmed |
  | The field at `+0x0C` is `MaxLayers`, the count of **layers** (master hash + six levels = 7), not the number of level records | switchbrew `InfoLevelHash.MaxLayers`; hacPack writes `num_levels = 0x7` and fills `level_headers[0...5]`; hactool ignores the field. Observed `7` on a real device | confirmed; the first implementation required 6 and rejected a real game's RomFS |
  | The level "block size" is a log2 shift | `ivfc_level_hdr_t.block_size`, used as `1 << block_size` | confirmed |
  | `romfs_hdr_t` is `0x50` bytes with those ten `u64` fields in that order | `romfs_hdr_t` | confirmed |
  | A directory entry is `0x18` bytes, name at `+0x18` | `romfs_direntry_t` | confirmed |
  | A file entry is `0x20` bytes, name at `+0x20` | `romfs_fentry_t` | confirmed |
  | A file's offset is relative to `data_offset`, which is relative to the RomFS header | `nca_visit_romfs_file`: `romfs_offset + header.data_offset + entry->offset` | confirmed |
  | An empty entry is `0xFFFFFFFF` | `ROMFS_ENTRY_EMPTY` | confirmed |
  | An update's RomFS is BKTR, not this layout | `bktr_superblock_t`, `CRYPT_BKTR = 4` | confirmed |
  | A RomFS section is gated on `0x2 == 0` **and** `0x3 == 3` | `PARTITION_ROMFS = 0`, `FS_TYPE_ROMFS = 3`, and `nca_process` dispatches on both | confirmed |
  | The IVFC level chain: master hash over level 0, level *i* hashed by level *i-1*'s data, `full_block = 1` | `nca_process_ivfc_section`, `nca_section_check_external_hash_table` | confirmed |
  | A file's bytes are at `romfs_offset + data_offset + entry->offset` | `nca_visit_romfs_file` | confirmed |
  | A directory's files go under its own path, its child under its own path, its sibling under its **parent's** path | `nca_visit_romfs_dir` | confirmed |
  | AES-XTS sectors are numbered from the section's start | `nca_section_fread`; the per-section `sector_num` starts at 0, and NCA0's own FS headers use `(offset - 0x400) >> 9` | confirmed |
  | AES-CTR's counter low half is the block's offset **within the NCA** (not in the section, not in the package) | `nca_section_fseek` calls `nca_update_ctr(ctr, ctx->offset + offset)` with `ctx->offset = media_to_real(media_start_offset)`, an NCA-relative number | confirmed by reading; first implemented the wrong way (package offset), which failed on a device — see handover |
  | The final short block is zero-padded then hashed over the **whole** block | `memset(block, 0, read_size)` before the short read, then `sha256_hash_buffer(..., full_block ? block_size : read_size)` | confirmed |

- **Device-tested and real-dump-tested.** Build 70, iPhone16,1, iOS 27.0.1, on
  `The King is Watching [0100F2B023A26000][v0].nsp`: the section decrypted with the
  ticket's title key and the NCA-relative CTR counter, the master hash matched, all
  **six IVFC levels and 33,114 blocks** verified, the metadata parsed and **37 files**
  were extracted, each read back and hashed. That is the reference check above being
  exercised by a real game rather than by a fixture built to agree with it — including
  the `MaxLayers 7` rule, which the first implementation got wrong and a real device
  exposed.
- **Still one title, one device, one run.** It says nothing about another game, an
  update, a DLC, an XCI or an NSZ, and it is not evidence that a second run of the
  same package behaves identically.

What it does not do: merge an update. An update's RomFS is a BKTR patch, with a
relocation table and per-subsection counters, and it is refused by name rather
than half-read. So RomFS output today is the base game's data only. It also refuses
an image holding two paths that differ only in case: the RomFS is case-sensitive and
iOS's volume is not, so those would be one file on the device.

It also does not carry a directory that holds no files. The extraction manifest lists
files, so an empty directory in the RomFS metadata is dropped and never reaches the
disk or the image — while upstream's packer walks a folder and keeps it. A game that
counts a directory's entries, or opens one it expects to exist, would see the
difference. Fixing it means recording directories in the extraction manifest (a
format bump, and the checkpoint with it), which is the next change to this stage
rather than a claim that it already works.

### The game-data image in detail

The image exists because of a measurement, not a preference: a 15.9 GiB game packed
whole is 372,660 archive entries and iOS refuses the install with
`PackageExtractionFailed`, and copying its 300,000 files one at a time through Files
runs the phone's file service out of open files.

- **In source.** `App/Sources/Backend/Archive/GameDataArchive.swift` writes one
  `RomFS.img` in nxnative's `DMROMFS1` layout, plus an `archive.json` that covers it.
  Entries are breadth-first with each directory's children sorted by name bytes, so a
  path is found by binary search per component and a listing is one contiguous run.
  The index is written last, so a copy cut off part way is refused rather than
  mounted.
- **Reference-checked, and the format is not this project's own.** The layout, the
  entry record, the breadth-first numbering, the sorted child runs and the
  `DMROMFSID1` identity line are all taken from `dm/tools/romfs_image.py` at upstream
  `0c07813`, and the host reads that format. The identity is additionally recomputed
  in the tests from upstream's description of it (FNV-1a 64 over the header and
  index), independently of the code under test. The guards in `romfs_image_open` are
  transcribed in `App/Tests/HostImageCompatibilityTests.swift` and run over this
  writer's output — a transcription, not the C, so it establishes that every stated
  rule is satisfied, not that the host accepted the file.
- **Unit-tested.** `App/Tests/GameDataArchiveTests.swift` builds a synthetic
  extracted RomFS and checks the round trip of every file's bytes, nested lookups two
  levels deep, binary-search lookup over 200 paths, the breadth-first entry order, the
  header's own sizes, the identity line, and that a second run rewrites nothing. It
  also checks every refusal: a file that changed since the extraction was verified, a
  missing file, a path that could escape, an edited manifest, a truncated image, a
  missing image, a damaged data byte, an edited index, a cancelled run publishing
  nothing, a failed run leaving the previous image intact, and bounded read-back
  pieces.
- **Written and read back on a device, from a real dump.** Build 70 wrote
  541,403,418 bytes from the real extraction — 37 files, 42 entries, a 1,805-byte
  index — then read every file out of the image in 1 MiB pieces and matched its
  SHA-256. What remains unproven is the other side: **no host has mounted it**, and
  the host's own C loader has never been compiled against a SwitchForge image.
- **What is missing around it.** A reader exists and is tested, but the host's
  filesystem layer that would answer a game's file calls from an image does not, and
  neither does the Files import screen. Until those exist the image is a verified
  artifact, not something a game can use.

What it does not do: compress. The image holds the bytes verbatim, which is
deliberate — the host reads file ranges straight out of it and a compressed container
would put a decompressor in the read path. It also cannot mark a file as damaged
(upstream's `flags` byte is 1 in that case): this writer only images what it verified,
and its reader refuses a flagged entry rather than mounting it.

### The Mach-O writer in detail

Appending a section to an already-linked executable is the newest stage that does
not need a game, and its state is worth spelling out the same way:

- **In source.** `MachOWriter.swift` takes a parsed `MachO.Image` and a list of
  segments to add, and produces a new file: existing commands preserved in order,
  `LC_CODE_SIGNATURE` and the blob it pointed at removed, `__LINKEDIT`'s file size
  shrunk to what is left, the new commands written into the header padding the
  linker left, and the new content placed in a gap opened just before `__LINKEDIT`,
  which then moves up by that gap so it stays last in the file — the layout the signer
  requires, with every load-command offset into it patched.
- **Unit-tested.** `App/Tests/MachOWriterTests.swift` proves placement, the
  16 KB alignment `loader.c` requires, the segment protections, that nothing
  existing moves, that every kept command survives, that the stale signature is
  gone, and that a template without enough header padding is refused with the
  numbers rather than overwritten.
- **Run on a real executable, in CI.** The workflow builds a small Swift harness
  from the same two source files, runs it over the `SwitchForge` executable that
  same job produced, and then reads the result with Apple's own `otool`: the reserved
  `__TEXT,__dmcode` section must be listed, every original segment must still be
  there, the segment count must be unchanged, `LC_CODE_SIGNATURE` must be gone, and
  the seven marker bytes must be at the offset `otool` reports for `__dmcode`.
- **The append route was measured and abandoned.** The first layout appended a second
  executable segment, `__DMPOCT`. Two runs failed `codesign --verify --deep --strict`
  with `main executable failed strict validation` — once with a one-megabyte virtual
  gap above `__LINKEDIT`, once with the virtual ranges packed tight — while the
  unrewritten app IPA signed by the same step in the same run passed. Neither of the
  two explanations the project had offered survived, and **no cause was established**;
  `loader.c` records the one-executable-segment rule upstream works under, which is
  why the in-place route removes the shape rather than explaining the refusal.
- **Signs and passes strict validation, in CI.** The writer fills a section the linker
  reserved inside `__TEXT`, adding no load command and moving no byte, and CI counts
  the executable segments and fails if the count is not one. Build 109 (job
  `133456897192`) reports 5 segments and 46 load commands before and after, one
  executable segment (`__TEXT`), the marker at the offset `otool` reports, and
  `codesign --verify --deep --strict` returning `valid on disk` / `satisfies its
  Designated Requirement`. [docs/executable-generation.md](executable-generation.md)
  has the table.
- **Not device-tested.** The separate `machotest` IPA carries the same rewritten
  executable and is built and signed by CI, but nothing has yet confirmed that iOS
  launches a rewritten executable or that `getsectiondata` returns the marker.
  Settings › Executable runs that check, and it reports plainly when the running build
  carries no marker, which is the ordinary IPA's case.

What it does not do: rewrite a real game's modules into sections. It takes bytes
and a name; producing those bytes is the module-rewriting stage, which is not built.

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
