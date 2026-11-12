import Foundation
import CryptoKit

/// Builds a synthetic RomFS section with a real IVFC chain, so the reader can be
/// tested against content it did not itself describe.
///
/// The layout follows hactool's `ivfc.h` and `nca_process_ivfc_section`:
///
/// - Levels are laid out consecutively, because level *i*'s hash table **is**
///   level *i-1*'s data. So `logical_offset(i) = logical_offset(i-1) + size(i-1)`,
///   and level 5's offset is where the RomFS header starts.
/// - Each level hashes its data in blocks of `1 << block_size_log2` bytes, and the
///   last block is zero-padded to a whole block before hashing — the rule that
///   differs from HierarchicalSha256.
/// - The master hash at 0xC0 of the IVFC header is the hash of level 0's data.
///
/// Nothing here is game content: the files are a few bytes of known text.
enum SyntheticRomFS {

    /// The IVFC header as it sits inside an NCA FS header, which is where the
    /// reader looks for it.
    static let fsHeaderOffset = 0x8

    struct Built {
        /// The whole encrypted section, ready to be placed after an NCA header.
        var section: [UInt8]
        /// The IVFC header alone, to be written at FS header +0x8.
        var ivfcHeader: [UInt8]
        var romfsOffset: UInt64
        var files: [(path: String, bytes: [UInt8])]
        var blockSizeLog2: UInt32
        var levelSizes: [UInt64]
    }

    /// One directory holding one file, plus a subdirectory holding another.
    static func build(blockSizeLog2: UInt32 = 9) -> Built {
        let files: [(path: String, bytes: [UInt8])] = [
            ("a.txt", Array("HELLO".utf8)),
            ("data/b.bin", [0x01, 0x02, 0x03])
        ]

        let romfs = romfsImage(files: files)

        // Hash the levels bottom-up. Level 5 is the RomFS image itself.
        let blockSize = UInt64(1) << UInt64(blockSizeLog2)
        var sizes = [UInt64](repeating: 0, count: IVFC.maxLevels)
        sizes[IVFC.dataLevelIndex] = UInt64(romfs.count)
        for i in stride(from: IVFC.dataLevelIndex - 1, through: 0, by: -1) {
            let blocks = (sizes[i + 1] + blockSize - 1) / blockSize
            sizes[i] = blocks * 0x20
        }

        // Offsets follow from the sizes: level i's table is level i-1's data.
        var offsets = [UInt64](repeating: 0, count: IVFC.maxLevels)
        for i in 1..<IVFC.maxLevels { offsets[i] = offsets[i - 1] + sizes[i - 1] }
        let romfsOffset = offsets[IVFC.dataLevelIndex]
        let total = romfsOffset + UInt64(romfs.count)

        var section = [UInt8](repeating: 0, count: Int(total))
        section.replaceSubrange(Int(romfsOffset)..<Int(total), with: romfs)

        // Fill each level's hash table from the level below it.
        for i in stride(from: IVFC.dataLevelIndex - 1, through: 0, by: -1) {
            let blocks = (sizes[i + 1] + blockSize - 1) / blockSize
            var table: [UInt8] = []
            table.reserveCapacity(Int(sizes[i]))
            for block in 0..<blocks {
                let start = Int(offsets[i + 1] + block * blockSize)
                let want = Int(min(blockSize, sizes[i + 1] - block * blockSize))
                var chunk = Array(section[start..<(start + want)])
                // Zero-pad the final short block: IVFC hashes whole blocks.
                if want < Int(blockSize) {
                    chunk.append(contentsOf: [UInt8](repeating: 0, count: Int(blockSize) - want))
                }
                table.append(contentsOf: SHA256.hash(data: Data(chunk)))
            }
            section.replaceSubrange(Int(offsets[i])..<(Int(offsets[i]) + table.count), with: table)
        }

        // The master hash is the hash of level 0's data, block-padded the same way.
        var level0 = Array(section[0..<Int(sizes[0])])
        if level0.count < Int(blockSize) {
            level0.append(contentsOf: [UInt8](repeating: 0, count: Int(blockSize) - level0.count))
        }
        let masterHash = Array(SHA256.hash(data: Data(level0)))

        var ivfc = [UInt8](repeating: 0, count: IVFC.headerSize)
        SyntheticPackage.put(&ivfc, 0x00, Array("IVFC".utf8))
        SyntheticPackage.put(&ivfc, 0x04, SyntheticPackage.u32(0x0002_0000))
        SyntheticPackage.put(&ivfc, 0x08, SyntheticPackage.u32(0x20))
        SyntheticPackage.put(&ivfc, 0x0C, SyntheticPackage.u32(UInt32(IVFC.maxLevels)))
        for i in 0..<IVFC.maxLevels {
            let base = 0x10 + i * 0x18
            SyntheticPackage.put(&ivfc, base, SyntheticPackage.u64(offsets[i]))
            SyntheticPackage.put(&ivfc, base + 8, SyntheticPackage.u64(sizes[i]))
            SyntheticPackage.put(&ivfc, base + 0x10, SyntheticPackage.u32(blockSizeLog2))
        }
        SyntheticPackage.put(&ivfc, 0xC0, masterHash)

        return Built(
            section: section,
            ivfcHeader: ivfc,
            romfsOffset: romfsOffset,
            files: files,
            blockSizeLog2: blockSizeLog2,
            levelSizes: sizes
        )
    }

    /// A minimal but structurally correct RomFS: header, name tables, two files.
    static func romfsImage(files: [(path: String, bytes: [UInt8])]) -> [UInt8] {
        // Split the paths into one directory and its files.
        var directories: [(name: String, files: [(name: String, bytes: [UInt8])])] = [("", [])]
        for file in files {
            let parts = file.path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            if parts.count == 1 {
                directories[0].files.append((parts[0], file.bytes))
            } else {
                let directory = parts[0]
                let name = parts.dropFirst().joined(separator: "/")
                if let index = directories.firstIndex(where: { $0.name == directory }) {
                    directories[index].files.append((name, file.bytes))
                } else {
                    directories.append((directory, [(name, file.bytes)]))
                }
            }
        }

        // Directory metadata: root, then one entry per subdirectory.
        var dirMeta: [UInt8] = []
        var dirOffsets: [String: UInt32] = ["": 0]
        // Root: no parent, no sibling, child = first subdirectory, file = first root file.
        let rootFiles = directories[0].files
        var rootEntry = [UInt8](repeating: 0, count: 0x18)
        SyntheticPackage.put(&rootEntry, 0x00, SyntheticPackage.u32(PFS0EntryEmpty))
        SyntheticPackage.put(&rootEntry, 0x04, SyntheticPackage.u32(PFS0EntryEmpty))
        SyntheticPackage.put(&rootEntry, 0x08, SyntheticPackage.u32(
            directories.count > 1 ? 0x18 : PFS0EntryEmpty
        ))
        SyntheticPackage.put(&rootEntry, 0x0C, SyntheticPackage.u32(
            rootFiles.isEmpty ? PFS0EntryEmpty : 0
        ))
        dirMeta.append(contentsOf: rootEntry)

        var subdirectoryCount = 0
        for directory in directories.dropFirst() {
            dirOffsets[directory.name] = UInt32(dirMeta.count)
            var entry = [UInt8](repeating: 0, count: 0x18)
            SyntheticPackage.put(&entry, 0x00, SyntheticPackage.u32(0))       // parent = root
            SyntheticPackage.put(&entry, 0x04, SyntheticPackage.u32(
                subdirectoryCount + 1 < directories.count - 1
                    ? UInt32(dirMeta.count + 0x18 + directory.name.utf8.count) : PFS0EntryEmpty
            ))
            SyntheticPackage.put(&entry, 0x08, SyntheticPackage.u32(PFS0EntryEmpty))  // no child
            SyntheticPackage.put(&entry, 0x0C, SyntheticPackage.u32(0))      // first file, patched below
            SyntheticPackage.put(&entry, 0x14, SyntheticPackage.u32(UInt32(directory.name.utf8.count)))
            entry.append(contentsOf: Array(directory.name.utf8))
            dirMeta.append(contentsOf: entry)
            subdirectoryCount += 1
        }

        // File metadata: one entry per file, chained by sibling within its directory.
        var fileMeta: [UInt8] = []
        var fileOffsets: [String: UInt32] = [:]
        var data: [UInt8] = []
        for directory in directories {
            var first = PFS0EntryEmpty
            var previous: UInt32?
            for file in directory.files {
                let offset = UInt32(fileMeta.count)
                if first == PFS0EntryEmpty { first = offset }
                if let previous {
                    SyntheticPackage.put(
                        &fileMeta, Int(previous) + 0x04, SyntheticPackage.u32(offset)
                    )
                }
                var entry = [UInt8](repeating: 0, count: 0x20)
                SyntheticPackage.put(&entry, 0x00, SyntheticPackage.u32(dirOffsets[directory.name] ?? 0))
                SyntheticPackage.put(&entry, 0x04, SyntheticPackage.u32(PFS0EntryEmpty))
                SyntheticPackage.put(&entry, 0x08, SyntheticPackage.u64(UInt64(data.count)))
                SyntheticPackage.put(&entry, 0x10, SyntheticPackage.u64(UInt64(file.bytes.count)))
                SyntheticPackage.put(&entry, 0x1C, SyntheticPackage.u32(UInt32(file.name.utf8.count)))
                entry.append(contentsOf: Array(file.name.utf8))
                fileMeta.append(contentsOf: entry)
                data.append(contentsOf: file.bytes)
                fileOffsets[file.name] = offset
                previous = offset
            }
            if directory.name.isEmpty {
                SyntheticPackage.put(&dirMeta, 0x0C, SyntheticPackage.u32(first))
            } else if let at = dirOffsets[directory.name] {
                SyntheticPackage.put(&dirMeta, Int(at) + 0x0C, SyntheticPackage.u32(first))
            }
        }

        // Lay the image out: header, the two hash tables (unused by the reader, as
        // in hactool, but present and sized), the metadata tables, then the data.
        let dirHashOffset: UInt64 = 0x50
        let dirHashSize: UInt64 = 0x20
        let dirMetaOffset = dirHashOffset + dirHashSize
        let fileHashOffset = dirMetaOffset + UInt64(dirMeta.count)
        let fileHashSize: UInt64 = 0x20
        let fileMetaOffset = fileHashOffset + fileHashSize
        let dataOffset = (fileMetaOffset + UInt64(fileMeta.count) + 0xF) & ~0xF

        var image = [UInt8](repeating: 0, count: 0x50)
        SyntheticPackage.put(&image, 0x00, SyntheticPackage.u64(0x50))
        SyntheticPackage.put(&image, 0x08, SyntheticPackage.u64(dirHashOffset))
        SyntheticPackage.put(&image, 0x10, SyntheticPackage.u64(dirHashSize))
        SyntheticPackage.put(&image, 0x18, SyntheticPackage.u64(dirMetaOffset))
        SyntheticPackage.put(&image, 0x20, SyntheticPackage.u64(UInt64(dirMeta.count)))
        SyntheticPackage.put(&image, 0x28, SyntheticPackage.u64(fileHashOffset))
        SyntheticPackage.put(&image, 0x30, SyntheticPackage.u64(fileHashSize))
        SyntheticPackage.put(&image, 0x38, SyntheticPackage.u64(fileMetaOffset))
        SyntheticPackage.put(&image, 0x40, SyntheticPackage.u64(UInt64(fileMeta.count)))
        SyntheticPackage.put(&image, 0x48, SyntheticPackage.u64(dataOffset))

        image.append(contentsOf: [UInt8](repeating: 0, count: Int(dirHashSize)))
        image.append(contentsOf: dirMeta)
        image.append(contentsOf: [UInt8](repeating: 0, count: Int(fileHashSize)))
        image.append(contentsOf: fileMeta)
        while UInt64(image.count) < dataOffset {
            image.append(0)
        }
        image.append(contentsOf: data)
        return image
    }

    static let PFS0EntryEmpty: UInt32 = 0xFFFF_FFFF
}
