# Embedded module index

`DMMODIDX` begins at byte zero of the link-time `__TEXT,__dmcode` reservation. The first 4096 bytes are reserved for the index. Values are little-endian. Stored offsets are relative to the reservation; guest offsets are relative to the mapped module base. The index never grants a memory permission by itself.

## Header (32 bytes, both versions)

| Offset | Field |
| --- | --- |
| 0 | 8 bytes, `DMMODIDX` |
| 8 | u32 version, 1 or 2 |
| 12 | u32 flags, zero |
| 16 | u32 module count |
| 20 | u32 piece count, exactly three per module |
| 24 | u32 encoded byte count, including the header and both tables |
| 28 | u32 reserved, zero |

The module table follows, then the piece table. A nonempty index fits entirely in the 4096-byte region: at most 21 modules in v1 or 18 in v2. Names are case-sensitive, unique, 1–10 ASCII letters, digits, underscores or hyphens, zero-padded to 16 bytes. Build IDs are the nonzero first 16 bytes of the module build ID, not ASCII hex.

## Module record

| Offset | Field |
| --- | --- |
| 0 | 16-byte name |
| 16 | 16-byte build ID |
| 32 | u32 index of first piece (three times the module ordinal) |
| 36 | u32 piece count (3) |
| 40 | u64 stored image base |
| 48 | u64 stored image size, sum of the piece lengths |
| 56 | u64 guest text end, exclusive, before rounding |
| 64 | u64 guest patch offset |
| 72 | **V2:** u64 guest virtual span |
| 80 | **V2:** u64 initialized non-text size, starting at the rounded guest text end (includes rodata) |
| 88 | **V2:** u64 BSS size, starting at the end of initialized bytes |

V1 records end at byte 72. V1 requires `guest patch offset <= stored image size`. A v1 executable-flagged patch record may describe legacy zero padding; reading it does not imply the range is mappable or that the VM extent is known. The v1 Swift codec is unchanged. The C reader preserves v1 interpretation and reports no v2-only extents for v1.

V2 records end at byte 96. The rounded text end, initialized extent and BSS must fit before the guest patch offset; remaining guest bytes before the patch are not stored by v2 and can include alignment gaps and the thread-slot page. The guest span ends exactly after the patch, or at its offset if the patch is empty. V2 does not compare guest patch offsets against stored size. The writer obtains the initialized and BSS boundaries from MOD0 and refuses to omit nonzero bytes from the zero-fill interval. It emits v1 for plans without MOD0 extents and refuses mixed-version plans. The existing Swift diagnostic codec only reads v1; runtime readers use the version-dispatching C codec.

## Piece record (40 bytes, both versions)

| Offset | Field |
| --- | --- |
| 0 | 16-byte name: `__dm<name>x0`, `__img`, `__dm<name>x1`, in that order |
| 16 | u64 stored offset |
| 24 | u64 stored length |
| 32 | u32 flags: 1 for text and patch, 0 for initialized bytes |
| 36 | u32 reserved, zero |

A 16-byte piece name is not NUL-terminated. Module bases are 16 KiB aligned after the index region and stored modules do not overlap. Pieces are contiguous, have four-byte aligned offsets and lengths, and fill their stored image. Text is nonempty, with stored length equal to its guest end rounded up to 16 KiB; the guest patch offset is also page-aligned and no earlier than the rounded text end. V2 requires any nonempty patch to have both a page-aligned stored start and a whole-page length. The preceding stored initialized range is padded with zero bytes to 16 KiB when followed by a patch, otherwise to four bytes. The stored length includes this padding; the initialized size does not. The last stored zero bytes may be left unwritten in the zero-filled reservation, but remain part of the signed image.

The layout adapter checks the index against the separately supplied runtime metadata and MOD0, applies the VM span limit, and validates the currently supported relocation subset. The mapper shares only signed RX pages, copies initialized bytes into separately protected guest data, and leaves BSS in anonymous non-executable memory. The Play preflight still refuses indexed startup. V2 does not supply gate records or certify that a module has been fully rewritten.
