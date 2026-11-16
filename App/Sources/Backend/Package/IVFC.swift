import Foundation
import CryptoKit

/// The integrity layer a RomFS section carries: IVFC.
///
/// It is **not** the same mechanism as the HierarchicalSha256 table a PartitionFS
/// section carries, and the difference is the thing that is easiest to get wrong:
///
/// - HierarchicalSha256 (ExeFS) hashes each data block over its **actual** length,
///   so a short final block is hashed short. hactool calls this with
///   `full_block = 0`.
/// - IVFC (RomFS) zero-pads the final short block up to the block size and hashes
///   the **whole block**. hactool calls this with `full_block = 1`, and the padding
///   it hashes is the zero fill in `nca_section_check_external_hash_table`.
///
/// Using one rule for the other silently rejects a correct section or, worse,
/// accepts a damaged one. Both are implemented separately and named after the
/// hactool argument so the distinction cannot drift.
///
/// Layout, from hactool's `ivfc.h` (`ivfc_hdr_t`, 0xE0 bytes) and switchbrew's
/// `IntegrityMetaInfo` / `InfoLevelHash`:
///
///     0x00  u32  magic "IVFC"
///     0x04  u32  id (version)
///     0x08  u32  master hash size
///     0x0C  u32  MaxLayers: the number of LAYERS, which is 7 for an NCA RomFS
///     0x10  6 × level record (0x18 bytes each, 0x90 in all):
///              u64 logical offset, u64 hash data size, u32 block size (log2), u32 reserved
///     0xA0  0x20 signature salt (hactool: reserved)
///     0xC0  0x20 master hash
///
/// **The field at 0x0C counts layers, not level records.** The layers are the
/// master hash (which lives in the header and is not a record) plus the six hashed
/// levels (which are the six records). 1 + 6 = 7. That is why a real header says 7
/// while carrying six records, and why the record array is still 6 long:
///
/// - hactool's `IVFC_MAX_LEVEL` is 6 and it ignores the field entirely;
/// - switchbrew gives `Levels` as 0x90 bytes, which is 6 × 0x18, and names 0x0C
///   `MaxLayers`;
/// - hacPack writes `num_levels = 0x7` while building exactly
///   `level_headers[0...5]`.
///
/// A seventh record would start at 0xA0, inside the salt, so 7 cannot mean seven
/// records. An earlier version of this file called the field "number of levels",
/// required it to be 6, and so rejected every real RomFS (observed on a device,
/// The King is Watching: "declares 7 level(s)").
///
/// The level record's "block size" is a **log2 shift**, not a byte count: hactool
/// computes `1 << block_size`. A reader that treats it as a size asks for a
/// 20-byte block on real content.
struct IVFC {

    static let headerSize = 0xE0
    /// The number of level records, hactool's `IVFC_MAX_LEVEL`.
    static let maxLevels = 6
    /// What the field at 0x0C holds for an NCA RomFS: the master-hash layer plus the
    /// six levels. Any other value describes a layout this reader has not been
    /// checked against (Nintendo's format allows fewer layers, which save data
    /// uses), and is refused rather than guessed at.
    static let expectedLayerCount = maxLevels + 1
    /// The master hash is a SHA-256, and switchbrew's `IntegrityMetaInfo` puts its
    /// length in the header. Anything else is a variant this reader does not know.
    static let masterHashSize: UInt32 = 0x20
    /// hactool's `IVFC_MAX_LEVEL - 1`: the RomFS itself is the last level.
    static let dataLevelIndex = maxLevels - 1

    struct Level {
        var logicalOffset: UInt64
        var hashDataSize: UInt64
        var blockSizeLog2: UInt32

        /// The block size in bytes, or 0 when the field cannot describe one.
        var blockSize: UInt64 {
            guard blockSizeLog2 >= 5, blockSizeLog2 < 31 else { return 0 }
            return UInt64(1) << UInt64(blockSizeLog2)
        }
    }

    enum Error: LocalizedError {
        case notIVFC(found: String)
        case tooShort
        case unsupportedLayerCount(UInt32)
        case badMasterHashSize(UInt32)
        case badLevel(Int, String)
        case hashTableTooSmall(level: Int, need: Int, have: UInt64)
        case masterHashMismatch
        case levelMismatch(level: Int, block: Int, blocks: Int, offset: UInt64)
        case romfsOffsetOutsideSection(UInt64, UInt64)
        /// The build was stopped. Its own case so a stop is never reported as a damaged
        /// section: nothing has been written at this point.
        case cancelled

        var errorDescription: String? {
            switch self {
            case .notIVFC(let found):
                return "This section does not begin with an IVFC header (it began \(found)), so it is not the "
                    + "wrapped RomFS this reader opens."
            case .tooShort:
                return "The section is smaller than an IVFC header (0x\(String(IVFC.headerSize, radix: 16)) bytes)."
            case .unsupportedLayerCount(let count):
                return "This IVFC header declares \(count) layer(s) (its MaxLayers field, which counts the "
                    + "master-hash layer plus the hashed levels). An NCA RomFS declares \(IVFC.expectedLayerCount): the "
                    + "master hash and \(IVFC.maxLevels) levels. This reader does not guess at how another "
                    + "count would be laid out, so nothing was read."
            case .badMasterHashSize(let size):
                return "This IVFC header says its master hash is \(size) bytes; an NCA RomFS master hash is "
                    + "SHA-256, so it is \(IVFC.masterHashSize)."
            case .badLevel(let index, let why):
                return "IVFC level \(index) is not usable: \(why)"
            case .hashTableTooSmall(let level, let need, let have):
                return "IVFC level \(level) needs \(need) bytes of hashes but the level above it holds \(have)."
            case .masterHashMismatch:
                return "The IVFC master hash does not match the section's first hash table, so the section is "
                    + "damaged or the key is wrong. Nothing was written."
            case .levelMismatch(let level, let block, let blocks, let offset):
                return "IVFC level \(level), data block \(block + 1) of \(blocks) at 0x"
                    + "\(String(offset, radix: 16)) does not match its hash, so the content is damaged. "
                    + "Nothing was written."
            case .romfsOffsetOutsideSection(let offset, let sectionLength):
                return "The IVFC says the RomFS starts at 0x\(String(offset, radix: 16)) but the section is "
                    + "\(sectionLength) bytes."
            case .cancelled:
                return "The build was stopped while the section was being verified, so nothing was extracted."
            }
        }
    }

    /// The header's id (version) field at 0x04. Recorded, not enforced: hacPack writes
    /// 0x20000 and the references do not say another value is invalid.
    var id: UInt32
    /// The field at 0x0C, **layers** including the master-hash layer. Always
    /// `IVFC.layerCount` once parsed. It is not the length of `levels`.
    var layerCount: UInt32
    /// The six level records, `IVFC.maxLevels` of them.
    var levels: [Level]
    var masterHash: [UInt8]

    /// Where the RomFS header sits, relative to the start of the section.
    var romfsOffset: UInt64 { levels[IVFC.dataLevelIndex].logicalOffset }

    /// Where the IVFC header sits inside a section's FS header.
    ///
    /// It is **not** at the start of the section's data. hactool keeps it in the
    /// decrypted NCA header: `nca_process_ivfc_section` reads
    /// `section->header->romfs_superblock`, and the FS header's filesystem data
    /// begins at +0x8, the same offset the HierarchicalSha256 data uses for a
    /// PartitionFS section. The level `logical_offset`s are then relative to the
    /// section's own start.
    static let fsHeaderOffset = 0x8

    /// Parses the IVFC header out of a 0x200-byte FS header.
    static func parse(fsHeader: [UInt8]) throws -> IVFC {
        guard fsHeader.count >= fsHeaderOffset + headerSize else { throw Error.tooShort }
        return try parse(Array(fsHeader[fsHeaderOffset..<(fsHeaderOffset + headerSize)]))
    }

    static func parse(_ bytes: [UInt8]) throws -> IVFC {
        guard bytes.count >= headerSize else { throw Error.tooShort }
        guard bytes[0] == 0x49, bytes[1] == 0x56, bytes[2] == 0x46, bytes[3] == 0x43 else {
            let magic = bytes.prefix(4).map { String(format: "%02X", $0) }.joined(separator: " ")
            throw Error.notIVFC(found: magic)
        }

        var levels: [Level] = []
        for i in 0..<maxLevels {
            let base = 0x10 + i * 0x18
            levels.append(Level(
                logicalOffset: PFS0.readU64(bytes, base),
                hashDataSize: PFS0.readU64(bytes, base + 8),
                blockSizeLog2: PFS0.readU32(bytes, base + 0x10)
            ))
        }

        // hactool ignores this field and always walks IVFC_MAX_LEVEL records. This
        // reader validates it instead, as a LAYER count: master hash + six levels =
        // 7. A header that says something else describes a layout this code has not
        // been checked against, and reading six records of it anyway would be a
        // guess. (6 is refused too: it was the old, wrong expectation, and nothing
        // in the references says an NCA RomFS ever carries it.)
        let declaredLayers = PFS0.readU32(bytes, 0x0C)
        let declaredHashSize = PFS0.readU32(bytes, 0x08)
        let id = PFS0.readU32(bytes, 0x04)
        Diagnostics.debug(.ivfc, "IVFC header", [
            "id 0x\(String(id, radix: 16))",
            "master hash size \(declaredHashSize)",
            "MaxLayers \(declaredLayers) (expected \(expectedLayerCount): the master hash + \(maxLevels) levels)",
            "level records: "
                + levels.enumerated().map { index, level in
                    "[\(index)] offset 0x\(String(level.logicalOffset, radix: 16)) "
                        + "size 0x\(String(level.hashDataSize, radix: 16)) log2 block \(level.blockSizeLog2)"
                }.joined(separator: "; ")
        ])
        guard declaredLayers == UInt32(expectedLayerCount) else {
            Diagnostics.error(.ivfc, "Unsupported IVFC layer count", [
                "MaxLayers \(declaredLayers), expected \(expectedLayerCount)"
            ])
            throw Error.unsupportedLayerCount(declaredLayers)
        }
        guard declaredHashSize == masterHashSize else {
            Diagnostics.error(.ivfc, "Unsupported IVFC master hash size", ["\(declaredHashSize) bytes"])
            throw Error.badMasterHashSize(declaredHashSize)
        }

        return IVFC(
            id: id,
            layerCount: declaredLayers,
            levels: levels,
            masterHash: Array(bytes[0xC0..<0xE0])
        )
    }

    /// What checking one level found.
    struct LevelReport {
        var index: Int
        var dataOffset: UInt64
        var dataSize: UInt64
        var blockSize: UInt64
        var blocks: Int
    }

    /// Checks every level, in order, exactly as hactool's `nca_process_ivfc_section`
    /// does: the master hash covers level 0's data, and level *i*'s data is covered
    /// by the hash table at level *i-1*'s offset.
    ///
    /// Nothing is read twice and nothing is held: each block is read, hashed and
    /// dropped, so a multi-gigabyte level costs one block of memory.
    /// `through` limits how many levels are checked. One level is the master hash
    /// alone, which is the cheap test that decides whether a section key is right;
    /// all six is the full proof, which walks the whole section once.
    /// `isCancelled` is asked between data blocks, which is where a stop is cheap: the
    /// full walk hashes the whole section one block at a time, so on a 15 GB game this
    /// loop can run for minutes and a stop that only arrived between files would leave
    /// the user waiting for it. A locked flag read is negligible next to hashing a
    /// block, so asking every block costs nothing measurable.
    static func verify(
        section: SectionReader,
        header: IVFC,
        through levelCount: Int = maxLevels,
        isCancelled: () -> Bool = { false }
    ) throws -> [LevelReport] {
        guard header.romfsOffset < section.sectionLength else {
            throw Error.romfsOffsetOutsideSection(header.romfsOffset, section.sectionLength)
        }
        let limit = min(max(levelCount, 1), maxLevels)
        Diagnostics.debug(.ivfc, "Verifying \(limit) of \(maxLevels) IVFC level(s)", [
            "section \(section.sectionLength) byte(s) at 0x\(String(section.sectionOffset, radix: 16))",
            "cipher \(section.cipher)",
            "romfs offset 0x\(String(header.romfsOffset, radix: 16))",
            "master hash \(header.masterHash.prefix(8).map { String(format: "%02x", $0) }.joined())…"
        ])

        var reports: [LevelReport] = []

        for i in 0..<limit {
            let level = header.levels[i]
            let blockSize = level.blockSize
            guard blockSize >= 0x20, blockSize <= 0x10_0000, isPowerOfTwo(blockSize) else {
                Diagnostics.error(.ivfc, "Level \(i) has an unusable block size", [
                    "block_size_log2 \(level.blockSizeLog2)",
                    "computed \(blockSize)"
                ])
                throw Error.badLevel(
                    i, "its block size field is \(level.blockSizeLog2), which is not a usable power of two"
                )
            }
            guard level.hashDataSize > 0 else {
                Diagnostics.error(.ivfc, "Level \(i) describes no data")
                throw Error.badLevel(i, "it describes no data")
            }
            guard level.logicalOffset <= section.sectionLength,
                  level.hashDataSize <= section.sectionLength - level.logicalOffset else {
                Diagnostics.error(.ivfc, "Level \(i) lies outside the section", [
                    "offset \(level.logicalOffset), size \(level.hashDataSize), "
                        + "section \(section.sectionLength)"
                ])
                throw Error.badLevel(i, "its data lies outside the section")
            }

            let blocks = Int((level.hashDataSize + blockSize - 1) / blockSize)
            // `blocks * 0x20` is the hash table's size, and it is computed as an
            // Int before it is compared with anything. A level claiming a size
            // that would overflow that multiply is refused here rather than
            // trapping on the user's phone.
            guard blocks > 0, blocks <= Int.max / 0x20 else {
                Diagnostics.error(.ivfc, "Level \(i) needs more hashes than can be indexed", ["blocks \(blocks)"])
                throw Error.badLevel(i, "it needs \(blocks) hash(es), which is more than this reader can index")
            }
            let hashTable: [UInt8]
            if i == 0 {
                hashTable = header.masterHash
            } else {
                let previous = header.levels[i - 1]
                let need = blocks * 0x20
                guard UInt64(need) <= previous.hashDataSize else {
                    Diagnostics.error(.ivfc, "Level \(i)'s hash table does not fit level \(i - 1)", [
                        "needs \(need) byte(s), level \(i - 1) holds \(previous.hashDataSize)"
                    ])
                    throw Error.hashTableTooSmall(level: i, need: need, have: previous.hashDataSize)
                }
                hashTable = try section.read(offset: previous.logicalOffset, length: need)
            }
            guard hashTable.count >= blocks * 0x20 else {
                Diagnostics.error(.ivfc, "Level \(i)'s hash table read back short", [
                    "needs \(blocks * 0x20), read \(hashTable.count)"
                ])
                throw Error.hashTableTooSmall(level: i, need: blocks * 0x20, have: UInt64(hashTable.count))
            }
            Diagnostics.debug(.ivfc, "Level \(i)", [
                "offset 0x\(String(level.logicalOffset, radix: 16))",
                "size \(level.hashDataSize)",
                "block size \(blockSize) (log2 \(level.blockSizeLog2))",
                "\(blocks) block(s)",
                "hashes from \(i == 0 ? "the master hash" : "level \(i - 1)")"
            ])

            for block in 0..<blocks {
                if isCancelled() { throw Error.cancelled }
                let dataOffset = UInt64(block) * blockSize
                let remaining = level.hashDataSize - dataOffset
                let readSize = Int(min(blockSize, remaining))

                var data = try section.read(offset: level.logicalOffset + dataOffset, length: readSize)
                if readSize < Int(blockSize) {
                    // IVFC hashes the whole block, zero-padded. This is the rule that
                    // differs from HierarchicalSha256 and must not be shared with it.
                    data.append(contentsOf: [UInt8](repeating: 0, count: Int(blockSize) - readSize))
                }

                let digest = Array(SHA256.hash(data: Data(data)))
                let expected = Array(hashTable[(block * 0x20)..<(block * 0x20 + 0x20)])
                guard digest == expected else {
                    // The one place a reader needs both hashes: it says whether the
                    // bytes are wrong (key, offset, cipher) or the table is.
                    Diagnostics.error(.ivfc, "Hash mismatch at level \(i), block \(block)", [
                        "data at 0x\(String(level.logicalOffset + dataOffset, radix: 16)), \(readSize) byte(s)"
                            + (readSize < Int(blockSize) ? " (final block, zero-padded to \(blockSize))" : ""),
                        "expected \(expected.map { String(format: "%02x", $0) }.joined())",
                        "found    \(digest.map { String(format: "%02x", $0) }.joined())",
                        "of \(blocks) block(s) in this level"
                    ])
                    if i == 0 {
                        throw Error.masterHashMismatch
                    }
                    throw Error.levelMismatch(
                        level: i, block: block, blocks: blocks, offset: level.logicalOffset + dataOffset
                    )
                }
                Diagnostics.recorder?.recordSampled(
                    .ivfc, .trace,
                    "level \(i) block \(block)/\(blocks) matched",
                    index: block
                )
            }

            reports.append(LevelReport(
                index: i,
                dataOffset: level.logicalOffset,
                dataSize: level.hashDataSize,
                blockSize: blockSize,
                blocks: blocks
            ))
        }

        return reports
    }

    private static func isPowerOfTwo(_ value: UInt64) -> Bool {
        value != 0 && (value & (value - 1)) == 0
    }
}
