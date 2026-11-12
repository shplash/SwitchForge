# The NSP import path, traced end to end

This is the investigation record for the real-device failure that reported:

> No NCA header could be decrypted, so the keys could not be checked against the
> content. The header did not decrypt to an NCA (it began `3E D1 10 D8`); either
> this is not an NCA or the header_key is wrong.

It records what the code actually does, in order, and what was wrong. It is
deliberately specific: every claim below is a line of code that exists.

## What works, what is untested, what was broken

**Works, and is exercised by tests:** PFS0 parsing, NCA header decryption, key
area decryption, section key derivation, section decryption, the master-hash
check, per-block hash verification, ExeFS extraction and read-back.

**Also in source and unit-tested:** RomFS extraction — IVFC verification, the
RomFS metadata walk, streaming writes, bounded read-back, a self-checking
manifest and a resumable checkpoint. It is not the same code path as ExeFS and
its rules are documented in [compatibility.md](compatibility.md).

**Was broken:** the AES-XTS tweak block. See "Root cause" below. Every
round-trip test passed while it was wrong, because the fixture encrypted with
the same wrong function.

**Untested, and honest about it:** nothing in this project has ever read a real
NSP, a real `prod.keys` or a real device. Every test uses synthetic bytes built
by `App/Tests/Fixtures/SyntheticPackage.swift` and
`App/Tests/Fixtures/SyntheticRomFS.swift`.

**Not implemented:** BKTR update merging, XCI/XCZ/NSZ, module rewriting, shader
translation, writing the game's code into an executable, IPA packaging.

## The 15 facts

1. **How the file is imported.** The user picks a file; the app copies it into
   the game's folder under `Documents`. `PackageInspector.scan(folder:)` lists
   what is there; `BuildPipeline.importStage` opens each file with
   `PackageScanner.scan(url:keys:)`.

2. **How the format is identified.** `PackageScanner.scan` reads the first
   `0x400` bytes and looks at four bytes only: `PFS0` at offset 0 is an NSP,
   `HEAD` at `0x100` is an XCI, anything else is reported as unrecognised. It
   does not guess from the file extension.

3. **How the PFS0 header is parsed.** `PFS0.read(reader:fileSize:)` reads `0x10`
   bytes: magic, `entryCount` (`u32` at 4), `stringTableSize` (`u32` at 8), then
   the entry table and name table in one read at `0x10`.

4. **How entries are discovered.** `entryCount` entries of `0x18` bytes each:
   `offset` (`u64`), `size` (`u64`), `nameOffset` (`u32`), plus four unused
   bytes. `entryCount` is capped at 100 000 and the name table at `0x0100_0000`
   so a corrupt header cannot make the app allocate gigabytes.

5. **How names are decoded.** From `nameOffset` into the name table, byte by
   byte, up to the first `0x00`. A name offset outside the table is a hard
   error, because the table's length is what makes the offset meaningful.

6. **Relative and absolute offsets.** An entry's `offset` is relative to the
   start of the file data area, which is `0x10 + entryCount * 0x18 +
   stringTableSize`. `absoluteOffset` is that sum plus `offset`. This is the
   number every later stage uses; `PFS0.dataOffset` is the base.

7. **Which NCA is selected.** Not the first one, and not one chosen by name.
   Every entry whose declared size is at least `0xC00` is treated as a
   *candidate* and a header decryption is attempted on it. The Program NCA is
   the one whose decrypted header says `contentType == .program`. A candidate
   that fails is recorded and the loop continues, so a decoy cannot block the
   real one.

8. **Its offset and size.** `absoluteOffset` and `size` from the entry table,
   checked first: `absoluteOffset + size` must not overflow and must not exceed
   the container's real length (`FileRangeReader.size`). An entry that fails is
   marked and never read, even if the file happens to contain bytes there.

9. **How the offset reaches the header reader.**
   `NCAHeader.read(reader:offset:headerKey:declaredSize:)`, called with the
   entry's `absoluteOffset` and `declaredSize`, which seeks to that offset and
   reads exactly `0xC00` bytes.

10. **How `header_key` is obtained and decoded.** `KeySet.load` reads the file
    as UTF-8, `KeySet.parse` splits on newlines (LF or CRLF), skips blanks and
    `#`/`;` comments, lowercases the name, and hex-decodes the value. A value
    that is not hex is recorded by name in `malformedNames` and not stored.
    `headerKey()` requires the name `header_key` and exactly 32 bytes. The value
    is never printed, logged, stored or sent anywhere.

11. **Which bytes go to AES-XTS.** Exactly the `0xC00` bytes read at the NCA's
    offset, decrypted as one buffer starting at data unit 0, so 6 data units of
    `0x200` bytes each.

12. **Which bytes are checked for `NCA3`.** Bytes `0x200…0x203` of the
    *decrypted* buffer, compared to `4E 43 41` (`"NCA"`). Offset `0x200` is the
    start of the second `0x200`-byte data unit.

13. **Why that mattered.** The reported bytes `3E D1 10 D8` were what the
    app found at `0x200`, which is exactly what a wrong tweak produces: bytes
    `0x000…0x1FF` decrypt correctly in any tweak layout, because data unit 0's
    tweak is zero everywhere. Only the second data unit onwards differs.

14. **What the error message did with that.** It printed the four bytes and
    offered two explanations — not an NCA, or the wrong `header_key` — and
    neither was true. The third possibility, a wrong tweak layout, was not
    representable because the code believed it tried both layouts already.

15. **What the "tried both" loop actually did.** `AESXTS.TweakOrder` had
    `littleEndian` writing the sector into bytes 0…7 LSB-first and `bigEndian`
    writing it into bytes 0…7 MSB-first. hactool writes it into bytes 8…15, MSB
    first. **Both options were wrong**, so the loop could not save anything: at
    sector 0 both agree and both decrypt correctly, and from sector 1 both
    produce noise.

## Root cause

`AESXTS` built the 128-bit tweak block in the wrong eight bytes.

hactool's `get_tweak` (`aes.c`):

```c
static void get_tweak(unsigned char *tweak, size_t sector) {
    for (int i = 0xF; i >= 0; i--) { /* Nintendo LE custom tweak */
        tweak[i] = (unsigned char)(sector & 0xFF);
        sector >>= 8;
    }
}
```

The loop runs from index `0xF` down to `0x0`, so the sector's most significant
byte lands at index `8` and the low byte at index `0xF`. Bytes `0x0…0x7` stay
zero.

The fix: `AESXTS.tweakBlock(sector:)` is now the only place that layout is
decided, and it writes `t[8 + i] = sector >> (8 * (7 - i))`.

The NCA offset and `header_key` were never implicated. Both were correct; the
tweak was not.

## Why the tests did not catch it

Every crypto test was a round trip: `SyntheticPackage` encrypted with
`AESXTS.encrypt`, and the reader decrypted with `AESXTS.decrypt`. Two mutually
wrong functions pass that. There was also a test named
`testXTSRoundTripsAndTheTweakOrderMatters`, which asserted that the *other*
order fails — it proved the two wrong orders differed from each other, not that
either was right.

`App/Tests/AESXTSKnownAnswerTests.swift` replaces that reasoning with published
values:

- IEEE Std 1619-2007 XTS vectors, as published in OpenSSL's
  `evpciph_aes_common.txt`, through `AESXTS.decrypt(_:key:tweak:)`.
- NIST SP 800-38A F.1.1 AES-128-ECB vectors, for the block cipher underneath.
- Direct checks on `tweakBlock(sector:)` for sectors 0, 1, `0x0102030405060708`
  and `0x8000000000000000`.

None of those expected values came from SwitchForge.

## PFS0 bounds, after the audit

Before: `PFS0.read` validated the header, the entry count, the name table size
and the name offsets, but never checked an entry's own range against the file.
An entry claiming 4 GB in a 600 MB file would have produced a read that ran off
the end of the member and into the next one.

After: each entry's `absoluteOffset + size` is checked against the container's
real length, with overflow reported rather than wrapped. A failing entry keeps
its place in the list, carries a `boundsProblem`, and is never read. The
container as a whole still parses, so one damaged entry does not hide the others.

PFS0's data is not hashed by the container itself; the integrity of an NSP's
members comes from the NCA headers and, inside a section, from the
HierarchicalSha256 table. See `docs/technical-research.md`.

## Diagnostics

`PackageScan.diagnostic` produces one line per entry: name, absolute offset,
declared size, and then either the decrypted content type or why no header came
out. It reports counts — entries, candidates, invalid bounds, headers decrypted
— and never a key, a title key or decrypted content.

The import and key stages in `BuildPipeline` report each of those separately, so
"the container was read" is never confused with "the headers decrypted" or with
"the keys opened the content".
