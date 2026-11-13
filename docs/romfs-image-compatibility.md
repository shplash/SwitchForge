# Is a SwitchForge image one nxnative can mount?

A byte-level comparison of the `DMROMFS1` image this project writes with the loader
nxnative actually runs (`dm/host/romfs_image.h`), and the tests that now hold the two
together. Written after the first real-device run produced an image — build 70,
541,403,418 bytes, 37 files, 42 entries — and before any host has been given one.

Short answer: **the bytes are compatible, and that is a claim about the C's rules, not
a result from the C.** The writer's output satisfies every check `romfs_image_open`
performs, established by reading those checks and by running a transcription of them
over the writer's output — which is not the same as compiling the header and calling
it. Three things are still missing, and none is a format defect: the host's C loader has
never been run against a SwitchForge image; the identity file `romfs.id` can now be
written (`RomFSIdentity`) and the host's real lookup paths are named (`HostBundle`), but
**nothing yet moves the image to `Documents/romfs.img`**; and the host itself is not
vendored, so there is nothing to mount with.

Two corrections to what this document first said about the host's lookup, both read from
`dm/ios/Sources/main.m`: `Documents/romfs.img` is matched **in any letter case**
(`romfs_document_images` uses `caseInsensitiveCompare:`), so the `RomFS.img` this project
writes is found there; and a **bundled** `<App>/romfs.img` is a supported location, being
nxnative's default `DM_COPY_ROMFS=YES` build. What the host never reads is an image in a
subfolder, and `GameData/RomFS.img` is exactly that.

## The two implementations

| | SwitchForge | nxnative |
|---|---|---|
| Writer | `App/Sources/Backend/Archive/GameDataArchive.swift`, `write(romFS:extraction:output:)` | `dm/tools/romfs_image.py`, `write()` / `layout()` |
| Reader | `GameDataArchive.open(at:)` and `Image` | `dm/host/romfs_image.h`, `romfs_image_open()` |
| Identity | `GameDataArchive.identityLine(of:)` | `dm/host/romfs_identity.h`, `romfs_id_of_image()` |

The format description both were written from is the comment block at the top of
`dm/tools/romfs_image.py`. That is precisely the risk: two implementations of one
prose description can share a mistake and agree. The NCA counter bug (`85f3c84`) is
this project's own example of that happening, so the compatibility test does not
round-trip the writer through this project's reader.

## Field by field

Every claim below was checked in the C, not in the comment.

| Field | nxnative's reader | SwitchForge's writer | Verdict |
|---|---|---|---|
| Magic | `memcmp(h, "DMROMFS1", 8)` | `magic = Array("DMROMFS1".utf8)` at 0 | match |
| Header size | `uint8_t h[32]`, `sizeof h` | `headerSize = 32` | match |
| Index offset | `memcpy(&ioff, h + 8, 8)` | `putU64(&header, 8, indexOffset)` | match |
| Index size | `memcpy(&isz, h + 16, 8)` | `putU64(&header, 16, indexSize)` | match |
| Entry count | `memcpy(&n, h + 24, 8)` | `putU64(&header, 24, UInt64(tree.nodes.count))` | match |
| Endianness | host is little-endian; the `.py` packer is `struct('<8sQQQ')` | written byte by byte, low byte first | match |
| Entry size | `_Static_assert(sizeof(img_ent) == 24)` | `entrySize = 24` | match |
| Entry layout | `uint64_t a, b; uint32_t name; uint16_t nlen; uint8_t type, flags` (packed) | `appendEntry`: 8 + 8 + 4 + 2 + 1 + 1 | match |
| Index position | `isz != st.st_size - ioff` is refused | the index is written last, then the header | match |
| Name pool | `m->names = (const char *)m->e + n * sizeof(img_ent)` | pool appended after `index`, `nameOffset` is a byte offset into it | match |
| Name encoding | raw bytes, compared with `memcmp` | UTF-8 bytes of the component, compared byte-wise | match |
| Separators | `memchr(name, '/', nlen)` is refused | a path is split on `/` before names are made | match |
| Case | byte comparison, never folded | byte comparison (`lexicographicallyPrecedes` on `[UInt8]`) | match |
| Name limit | `x->nlen > 0x300` is refused | `maxNameLength = 0x300`, refused above | match |
| `.` and `..` | refused | `check(path:)` refuses both | match |
| NUL in a name | refused | `!path.contains("\0")` | match |
| Directory entry | `a` = first child, `b` = child count | `node.firstChild`, `node.childCount` | match |
| File entry | `a` = data offset, `b` = size | `dataOffsets[fileIndex]`, `UInt64(node.file.bytes)` | match |
| Root | entry 0, `type == 0`, `nlen == 0` | `root` with `name: []`, written first | match |
| Numbering | breadth-first; `x->a == next_child` must hold | `Tree` appends children breadth-first, `firstChild = nodes.count` | match |
| Sort order | strictly increasing name bytes within a run | `children.sort { $0.name.lexicographicallyPrecedes($1.name) }` | match |
| File range | `a >= 32`, `a <= ioff`, `b <= ioff - a` | first file at `headerSize`, data ends at `indexOffset` | match |
| Alignment | none required | none applied | match |
| Padding | none | none | match |
| Flags | `0`, or `1` on a file only | always `0` | match (writer never needs `1`) |
| Footer / checksum | none | none | match |
| Identity | `DMROMFSID1 … size=… index=…`, FNV-1a 64 over header + index as LE words, last zero-padded | same, `identityLine(of:)` | match |

## Incompatibilities and divergences

None of these stops a mount. They are recorded because "compatible" is not the same
as "identical behaviour".

1. **The image is not where the host looks, and there is no `romfs.id`.**
   This is the one that matters. `dm/host/romfs_identity.h` compares the image at
   `Documents/romfs.img` against a `romfs.id` file inside the app bundle, written by
   `romfs_image.py --identity` with `title=`, `version=` and `build=`. SwitchForge
   writes `GameData/RomFS.img` with `archive.json` beside it, and computes the
   identity line but only stores it in that JSON. A vendored host would therefore
   report `ROMFS_ID_MISSING` (no image) or `ROMFS_ID_NONE` (no `romfs.id`) — not
   because the bytes are wrong, but because neither name exists. Making one
   consumable is a packaging decision: copy the image to `Documents/romfs.img` and
   emit `romfs.id` in the bundle. Not done here; recorded.
   (`RomFS.img` itself is the right name for an *extraction* folder: upstream's own
   tools look for it first, in `dm/tools/romfs.py` `source()`. The two names serve
   two different consumers, and SwitchForge currently produces only the first.)

2. **A damaged file.** The host mounts an image whose file entry carries
   `IMG_ENT_DAMAGED` and logs the count. SwitchForge refuses such an image
   (`indexInvalid`, "marked damaged"), because it only ever images bytes it verified
   against the NCA's own hashes. Deliberate; asserted in
   `testADamagedFileIsRefusedHereEvenThoughTheHostWouldMountIt`.

3. **An empty RomFS.** Upstream's packer writes a root-only image (32-byte header,
   24-byte index) for a tree with no files, and the host mounts it. SwitchForge
   refuses to write one (`noFiles`), because a game with no data section has no game
   data to ship. Deliberate, and covered by an existing test.

4. **Empty directories.** Upstream's packer walks a real folder and includes folders
   with no children. SwitchForge builds its tree from the extraction's *file* list, so
   a directory the RomFS declares but fills with nothing never becomes an entry. A
   game that stats an empty directory would not find it. Not observed; recorded as a
   risk.

5. **Two names differing only in case.** The format allows them — the host compares
   bytes — and the writer writes them correctly from a manifest. But the writer reads
   its bytes from a folder on the phone's volume, which is case-insensitive, so two
   such files collide during *extraction* (before the image stage) and the writer's
   hash check then fails loudly rather than producing a wrong image. Upstream solves
   the same problem on macOS with a `.dm-case-N` host name and an xattr; SwitchForge
   has no equivalent. Not fixed; the failure is at least loud.

6. **`.listing` artifacts.** Upstream's packer skips them, because a dump tool leaves
   one in every folder. SwitchForge reads a RomFS from an NCA, which cannot contain
   one, so there is nothing to skip.

7. **Reuse stamps.** Upstream writes `<image>.inputs.json` for `--reuse`; SwitchForge
   writes `archive.json` with a SHA-256 digest over the manifest and every file's
   hash. Different files, different purposes, neither read by the host.

## What changed

Nothing in the writer. No format defect was found, so no format change was made: the
image stage that produced build 70's 541 MB image is unchanged, and its bytes satisfy
the same rules a host's loader states.

Added: `App/Tests/HostImageCompatibilityTests.swift`, `Scripts/check-sources.sh`
checks that the compatibility test exists and that the writer's name limit has not
drifted, a `flash/romfs-compatibility` branch trigger in `build.yml`, and this
document.

## The tests, and why they are independent

`HostImageCompatibilityTests` carries a transcription of `romfs_image_open` — every
guard, in the C's order, with the C quoted above each one — and runs it over the
writer's output. It shares no code with `GameDataArchive`. If the transcription
accepted everything it would prove nothing, so a second test feeds it sixteen
mutations of a mountable image and requires each to be refused, and a third requires
SwitchForge's own reader to refuse the six of those it also checks.

Covered:

- **Shapes of tree:** one file; a one-byte file; an empty file; an empty file whose
  offset is exactly the end of the data region; two empty files; nested directories;
  names that prefix one another; unicode names; a ten-component path; 300 files in
  one directory; a file larger than the 1 MiB copy chunk.
- **Read back through the host's own lookup:** every path found, at the offset the
  index gives, with the bytes that went in, and every parent a directory.
- **Refused by the host:** wrong magic; an index not ending at the file's end; an
  index inside the header; an index past the end; zero entries; more entries than the
  index holds; a root that is a file; a root with a name; a file starting inside the
  header; a file running past the index; a directory carrying a damaged flag; a child
  run not starting where the last ended; children out of order; a name holding `/`; a
  name over `0x300`; a name pointing outside the pool; a truncated file.
- **Images SwitchForge did not write:** a hand-built image with a directory, an empty
  file at `a == ioff`, and an index size not a multiple of eight; names differing
  only in case; a name of exactly `0x300` and one of `0x301`; a damaged flag.
- **Identity:** recomputed from `romfs_identity.h`'s description by a different
  formulation, over a hand-built image with a 53-byte index; and a check that the
  identity does not cover file data at all.

The suite compiles and passes in CI, which is the only place it can run: the device
this was written on has no Xcode. What that proves is that the assertions hold. What
it does **not** prove is anything about the C: a transcription can be wrong in the
same direction as the code it transcribes, and this one has never been checked
against the header by a compiler.

## Memory and performance

- **The index is held whole**, in both implementations: the host `malloc`s `isz` and
  keeps it, and `openImage` reads it into `[UInt8]` and then into one `Entry` per
  entry with a `String` name. For Tears of the Kingdom's ~330,000 entries that is
  tens of megabytes — bounded by `maxEntries = 1_000_000`, which is the guard that
  keeps a hostile header from being an allocation the phone cannot survive.
- **File bytes are never held.** Writing copies in 1 MiB pieces hashing as it goes;
  reading streams in the same pieces; verification hashes the whole image a second
  time without ever holding more than one piece.
- **Two full passes over the game's data** happen on a first write: copy-with-hash,
  then read-back-with-hash. That is the price of the guarantee, and it is why a
  second run of the same extraction re-checks the published image instead of
  rewriting it.
- **A `FileHandle` per file copied**, closed by `defer`; the image's own handle is
  closed on every path including the error path. No descriptor is left open across
  the loop.
- **Integer conversions** go through `count(_:)` before any `UInt64` becomes an
  `Int`, because `Int(_:)` traps above `Int.max` and a damaged index could reach it.
  Offset arithmetic uses `addingReportingOverflow`.

## Remaining risks

1. The identity line and the file names the host consumes are not produced, so a
   vendored host would reject the image for the wrong reason. This is the next
   packaging task, not a format problem.
2. Empty directories are dropped (divergence 4).
3. A case-only name collision fails the extraction stage rather than being carried
   through (divergence 5).
4. **The host's loader has never been compiled against a SwitchForge image.** This is
   the one that matters most: everything above is a claim about the C's stated rules,
   made by reading them. Compiling `dm/host/romfs_image.h` — header-only, no
   dependencies — in CI and running `romfs_image_open` over an image this project
   writes would turn a transcription into a result. It needs the vendored header,
   which is not in this repository yet.
5. **No host has mounted the image**, so the file's name and the `romfs.id` check have
   never been exercised end to end. The image stage itself is device-proven as far as
   "it writes and re-reads its own output" — see the verdict below.

## What the device proved about the image

Build 70, iPhone16,1, iOS 27.0.1, from `The King is Watching`'s real RomFS: an image
of 541,403,418 bytes was written — 37 files, 42 index entries, 1,805-byte index,
identity `DMROMFSID1` with index hash prefix `ce6e4c88b19f9923` — then read back in
1 MiB pieces with every file's SHA-256 matched, and published with an `archive.json`
whose digest covers the manifest and every file's hash (prefix `5e3d34675f327fc7`).

That is evidence that the writer produces, verifies and re-reads an image from a real
game's data on the phone. It is **not** evidence that nxnative read it: nothing has,
and the identity's `size=`/`index=` pair was compared only against this project's own
recomputation.

## Verdict on build 70's image

The 541,403,418-byte image with 42 entries satisfies **every guard `romfs_image_open`
states** — its header, index, entry table, name pool, ordering, ranges and flags were
each checked against the C, and a transcription of those guards accepts the bytes. It
was written and read back on a phone from a real dump. What has not happened is the
step that would make this a result rather than a well-supported claim: the C has never
been compiled against it.

It is also **not** directly usable by nxnative today, because that host reads
`Documents/romfs.img` and checks it against a `romfs.id`, and SwitchForge produces
neither. Two separate gaps, then: proof on the reading side, packaging on the host's
side. Neither is a format defect.
