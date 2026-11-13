# Development

## What is here

```
SwitchForge/
  project.yml              XcodeGen manifest — the source of truth for the project
  App/Sources/
    SwitchForgeApp.swift
    Model/                 state, storage, orchestration
    Backend/               the four stage implementations that exist
    Views/                 SwiftUI
  docs/                    research, architecture, toolchain, licensing
  Scripts/                 helper scripts that run on a Mac or in CI
  .github/workflows/       build and release
```

The Xcode project is **generated**, never committed. Edit `project.yml`.

## Building

On a Mac with Xcode 16 or later and [XcodeGen](https://github.com/yonaskolb/XcodeGen):

```sh
brew install xcodegen
xcodegen generate
open SwitchForge.xcodeproj
```

The project builds unsigned on purpose (`CODE_SIGNING_ALLOWED: NO`), because the
released artefact is an unsigned IPA that a sideloading tool signs. To run on a
device from Xcode, set your team in Signing & Capabilities; that does not change
anything for the IPA.

Requirements: iOS 16.0, Swift 5.0, iPhone and iPad. Metal is required
(`UIRequiredDeviceCapabilities`), because runtime shader compilation is the one
backend component that works and it should not be offered to a device that cannot
do it.

## The parts that work, and how to exercise them

1. **Package inspection.** Import any file whose first bytes are `PFS0`, or an
   XCI with `HEAD` at 0x100, or a `NUP`. The Library shows the kind and a summary.
   A file with any other header is reported as unrecognised, never guessed at.
2. **Key file inspection.** Settings → Encryption keys → Import `prod.keys`. Only
   key *names* are stored. The summary shows the count and the highest
   `master_key_XX` generation, which is the thing that decides whether a game can
   be decrypted.
3. **Metal compilation.** Settings → Metal → Test Metal compilation. This
   compiles a small built-in MSL program with
   `MTLDevice.makeLibrary(source:options:)`, lists its functions, builds a compute
   pipeline from the kernel and reports the time in milliseconds. The same code
   path runs as the `metal` stage of a build.

## The parts that do not work

They are implemented as functions returning `.blocked` with the specific missing
component named. They are not stubs that return success. If you are tempted to
make one return `.done`, the honest thing to do instead is to make it actually
produce its output, because the next stage reads it.

## Adding a stage

`BuildPipeline.run` switches on the stage id. Add a function returning
`StageOutcome`, wire it in, and update `StageCatalog` so the UI describes it
correctly. Write output under `Builds/<job>/<stage>/` and publish it by rename, so
a kill mid-stage cannot leave a half-written file that the next stage trusts.

## Testing

There is a unit test target, `SwitchForgeTests`, and CI runs it on a simulator
before it builds for the device — in both the build and the release workflows.

```sh
xcodegen generate
xcodebuild -project SwitchForge.xcodeproj -scheme SwitchForge \
  -destination 'platform=iOS Simulator,name=iPhone 16' \
  CODE_SIGNING_ALLOWED=NO test
```

Nothing in the suite needs a game dump, `prod.keys` or a device.
`App/Tests/Fixtures/SyntheticPackage.swift` builds an NSP holding one Program NCA
from scratch — encrypted with the same primitives the reader decrypts with — so a
passing test means the reader reproduced known plaintext, not that it returned
without crashing. It can also produce the broken variants: a wrong master hash,
a damaged data block, a truncated hash table, an unsupported hash type, an
overstated section.

What is covered:

- `NCADecryptorTests` — the header and its key revision, the key area's four
  entries, the ticket path for a rights-ID NCA, AES-XTS round trips, AES-CTR
  counters and carries, and every refusal: wrong key, damaged ciphertext,
  damaged data, wrong or truncated hash table, out-of-range offsets, an
  unsupported hash type, a section larger than the memory limit.
- `AESXTSKnownAnswerTests` — published IEEE 1619 XTS and NIST AES-128-ECB
  vectors, plus direct checks on the tweak block's byte layout. These exist
  because a round trip through this project's own encryptor cannot tell a
  correct cipher from two mutually wrong ones, and an earlier version of
  `AESXTS` passed every round-trip test while decrypting real headers wrongly.
- `PFS0Tests` and `PackageIntegrityTests` — entry bounds against the container's
  real length, overflow, header bounds, every entry being a candidate whatever
  it is called, one failed candidate not blocking the others, and `prod.keys`
  parsing: case, CRLF, whitespace, comments, non-hex and duplicate names.
- `ExeFSExtractorTests` — the stage end to end. Files on disk are compared with
  what the fixture put in, the reported steps are checked for order, and every
  refusal is checked to leave the output folder empty.
- `RomFSTests` — the IVFC chain against a synthetic image that carries a real one:
  the header at its real FS-header offset, the log2 block size, a declared layer
  count or master hash size that is not the NCA's, every level verified, a damaged
  block named by level and offset, the zero-padded final block, and the refusals a
  damaged image earns. Plus the RomFS walk — nested directories, an empty
  directory, an empty file, a traversing name, a directory cycle — and the section
  reader across data-unit boundaries, a partial final unit, a CTR counter taken
  from the offset within the NCA, and an XTS tweak counted from the section rather
  than from the file.
- `IVFCHeaderTests` — the IVFC header assembled byte by byte from the documented
  layout, with literals and no constants from the parser: the observed
  `MaxLayers = 7` with six records, every other layer count refused (including 6),
  the master hash at `0xC0` and the salt not mistaken for a record, wrong magic,
  wrong master hash size, truncation, out-of-range block-size shifts, and the
  verifier against a corrupted master hash, intermediate level and final RomFS
  block, plus level geometry that is out of range or overflows.
- `CTRCounterTests` — the AES-CTR path against ground truth that does not come from
  the code under test: NIST SP 800-38A F.5.1 for `AESCTR`, a transcription of
  hactool's `nca_update_ctr` from raw header bytes for the counter, and ciphertext
  made with raw AES-ECB and an XOR. NCAs at offsets 0, `0xB90` and `0x2A5F0`,
  sections 0 and 1, unaligned and boundary-crossing reads, chunked and random access,
  a wrong NCA base that must not decrypt, geometry that is refused rather than
  corrected, and the key-selection split (rights ID → title key under the NCA's
  titlekek; none → key area).
- `RomFSExtractorTests` — the whole path from a synthetic NSP to a published
  folder: the manifest and its digest, a second run reporting "already extracted",
  a changed file forcing a rewrite, cancellation publishing nothing, a resumed run
  reusing what was written, a staging folder from another source being discarded, a
  failed run leaving the previous extraction intact, a wrong section key, an edited
  manifest, a manifest of another format, two entries naming one path, two names
  differing only in case, and read-back hashing a file larger than one chunk.
- `MachOTests` — parsing, every structural refusal, and the layout `loader.c`
  requires: 16 KB sections, the code in an executable segment, `__img` in a
  read/write one.
- `MachOWriterTests` — placement, alignment, protections, that nothing existing
  moves, that every kept command survives in order, that the stale signature and
  the blob it pointed at are gone, that the signer's own room is held back, and
  that a template without enough header padding is refused with the numbers.

Three units still have no tests, and should get them: `PackageInspector.inspect`,
`KeyFileInspector.inspect` (asserting the value side never reaches the summary),
and `MetalCompiler.compile` (which needs a device or a Metal-capable simulator).

`Scripts/check-sources.sh` runs the cheap structural checks CI relies on: that the
files exist, that the notices are bundled, that no game or key file is tracked,
that the package layer never prints, and that every stage outcome carries a note.

## Style

- Swift 5 language mode, no external dependencies. Every dependency in this app
  would be a dependency a sideloaded IPA has to carry, and the project's whole
  point is to avoid that.
- `@MainActor` on the model; backend work is `nonisolated` or in a detached task.
- User-facing strings say what happened and what to do next. A blocked stage's
  note names the missing component and what it would take to provide it.
- Comments explain *why*, with the evidence. "Blocked" without a reason is not
  useful to the person reading it in two months.
