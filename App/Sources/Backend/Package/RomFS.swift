import Foundation

/// The RomFS filesystem inside an NCA's RomFS section.
///
/// Structures are hactool's `ivfc.h`, which is where these offsets come from:
///
///     romfs_hdr_t (0x50 bytes)
///       0x00 u64 header_size          must be 0x50
///       0x08 u64 dir_hash_table_offset   0x10 u64 dir_hash_table_size
///       0x18 u64 dir_meta_table_offset   0x20 u64 dir_meta_table_size
///       0x28 u64 file_hash_table_offset  0x30 u64 file_hash_table_size
///       0x38 u64 file_meta_table_offset  0x40 u64 file_meta_table_size
///       0x48 u64 data_offset
///
///     romfs_direntry_t        u32 parent, sibling, child, file, hash, name_size; name
///     romfs_fentry_t          u32 parent, sibling; u64 offset, size; u32 hash, name_size; name
///
/// A metadata offset of `0xFFFFFFFF` means "none" (`ROMFS_ENTRY_EMPTY`). Directories
/// chain through `sibling` within the same parent, `child` descends, and `file`
/// starts a list of file entries that themselves chain through `sibling`. A file
/// entry's `offset` is relative to the header's `data_offset`, not to the header.
///
/// The traversal below is deliberately iterative and bounded. The metadata is
/// game data: a damaged or hostile image can point a `child` or `sibling` back at
/// itself, and a recursive walker would then hang or overflow the stack on the
/// user's phone rather than report a damaged image.
enum RomFS {

    static let headerSize = 0x50
    static let entryEmpty: UInt32 = 0xFFFF_FFFF
    /// Metadata is held in memory to keep reads few; a real image's is well under
    /// this, and anything larger is reported rather than allocated.
    static let metadataCap = 64 * 1024 * 1024
    /// A real game has thousands of files; a cycle would otherwise never end.
    static let nodeBudget = 1_000_000

    struct Header {
        var headerSize: UInt64
        var dirHashTableOffset: UInt64
        var dirHashTableSize: UInt64
        var dirMetaTableOffset: UInt64
        var dirMetaTableSize: UInt64
        var fileHashTableOffset: UInt64
        var fileHashTableSize: UInt64
        var fileMetaTableOffset: UInt64
        var fileMetaTableSize: UInt64
        var dataOffset: UInt64
    }

    /// One file in the image, resolved to where its bytes are.
    struct Entry {
        /// Path relative to the RomFS root, using `/` between components.
        var path: String
        /// Offset of the file's bytes, relative to the RomFS header.
        var offset: UInt64
        var size: UInt64
    }

    enum Error: LocalizedError {
        case tooShort
        case badHeaderSize(UInt64)
        case metadataTooLarge(String, UInt64)
        case metadataOutsideImage(String, UInt64, UInt64)
        case badEntry(String)
        case badName(String)
        case cycle(String)
        case tooManyNodes(Int)
        case fileOutsideImage(String, UInt64, UInt64)

        var errorDescription: String? {
            switch self {
            case .tooShort:
                return "The RomFS is smaller than its own 0x50-byte header."
            case .badHeaderSize(let size):
                return "The RomFS header says it is 0x\(String(size, radix: 16)) bytes; a usable one is 0x50."
            case .metadataTooLarge(let which, let size):
                return "The RomFS \(which) table is \(size) bytes, which is larger than this reader holds."
            case .metadataOutsideImage(let which, let offset, let size):
                return "The RomFS \(which) table (0x\(String(offset, radix: 16)) for \(size) bytes) lies "
                    + "outside the image."
            case .badEntry(let why):
                return "A RomFS metadata entry is not usable: \(why)"
            case .badName(let name):
                return "The RomFS holds a file name that cannot be written safely: \"\(name)\"."
            case .cycle(let why):
                return "The RomFS metadata points back at itself (\(why)), so the image is damaged."
            case .tooManyNodes(let cap):
                return "The RomFS lists more than \(cap) metadata entries, which no real game does."
            case .fileOutsideImage(let path, let offset, let size):
                return "The RomFS file \(path) (0x\(String(offset, radix: 16)) for \(size) bytes) lies outside "
                    + "the image, so the metadata is damaged."
            }
        }
    }

    // MARK: - Header

    static func parseHeader(_ bytes: [UInt8]) throws -> Header {
        guard bytes.count >= headerSize else { throw Error.tooShort }
        let header = Header(
            headerSize: PFS0.readU64(bytes, 0x00),
            dirHashTableOffset: PFS0.readU64(bytes, 0x08),
            dirHashTableSize: PFS0.readU64(bytes, 0x10),
            dirMetaTableOffset: PFS0.readU64(bytes, 0x18),
            dirMetaTableSize: PFS0.readU64(bytes, 0x20),
            fileHashTableOffset: PFS0.readU64(bytes, 0x28),
            fileHashTableSize: PFS0.readU64(bytes, 0x30),
            fileMetaTableOffset: PFS0.readU64(bytes, 0x38),
            fileMetaTableSize: PFS0.readU64(bytes, 0x40),
            dataOffset: PFS0.readU64(bytes, 0x48)
        )
        guard header.headerSize == UInt64(headerSize) else {
            throw Error.badHeaderSize(header.headerSize)
        }
        return header
    }

    // MARK: - Walking the metadata

    /// Every file the image holds, in the order a depth-first walk reaches them.
    ///
    /// `imageLength` is the size of the RomFS (the IVFC level-5 data), which every
    /// offset and size is checked against before anything is read from it.
    static func entries(
        section: SectionReader,
        romfsOffset: UInt64,
        imageLength: UInt64
    ) throws -> [Entry] {
        let headerBytes = try section.read(offset: romfsOffset, length: headerSize)
        let header = try parseHeader(headerBytes)

        try checkTable("directory metadata", header.dirMetaTableOffset,
                       header.dirMetaTableSize, imageLength)
        try checkTable("file metadata", header.fileMetaTableOffset,
                       header.fileMetaTableSize, imageLength)

        let dirTable = try section.read(
            offset: romfsOffset + header.dirMetaTableOffset,
            length: Int(header.dirMetaTableSize)
        )
        let fileTable = try section.read(
            offset: romfsOffset + header.fileMetaTableOffset,
            length: Int(header.fileMetaTableSize)
        )

        var out: [Entry] = []
        var visited = Set<UInt32>()
        var nodes = 0

        /// A directory to visit: its metadata offset, its path, and the path of the
        /// parent it hangs under (which its siblings are visited with — the rule
        /// hactool's `romfs_visit_dir` implements).
        struct Pending {
            var offset: UInt32
            var path: String
            var parentPath: String
        }
        var stack: [Pending] = [Pending(offset: 0, path: "", parentPath: "")]

        while let pending = stack.popLast() {
            nodes += 1
            guard nodes <= nodeBudget else { throw Error.tooManyNodes(nodeBudget) }
            guard visited.insert(pending.offset).inserted else {
                throw Error.cycle("directory entry at 0x\(String(pending.offset, radix: 16))")
            }

            let dir = try directoryEntry(in: dirTable, at: pending.offset)
            // hactool's filepath_append puts a separator between components; the root
            // entry has an empty name, so it contributes nothing.
            let path = join(pending.path, dir.name)

            if dir.file != entryEmpty {
                try appendFiles(
                    startingAt: dir.file,
                    into: path,
                    fileTable: fileTable,
                    dataOffset: header.dataOffset,
                    imageLength: imageLength,
                    visited: &visited,
                    nodes: &nodes,
                    out: &out
                )
            }
            if dir.child != entryEmpty {
                stack.append(Pending(offset: dir.child, path: path, parentPath: path))
            }
            if dir.sibling != entryEmpty {
                stack.append(Pending(offset: dir.sibling, path: pending.parentPath, parentPath: pending.parentPath))
            }
        }

        return out
    }

    private struct DirectoryEntry {
        var sibling: UInt32
        var child: UInt32
        var file: UInt32
        var name: String
    }

    private static func directoryEntry(in table: [UInt8], at offset: UInt32) throws -> DirectoryEntry {
        let base = Int(offset)
        guard base >= 0, base + 0x18 <= table.count else {
            throw Error.badEntry("a directory entry at 0x\(String(offset, radix: 16)) is outside the table")
        }
        let nameSize = Int(PFS0.readU32(table, base + 0x14))
        guard base + 0x18 + nameSize <= table.count else {
            throw Error.badEntry("a directory name at 0x\(String(offset, radix: 16)) runs past the table")
        }
        return DirectoryEntry(
            sibling: PFS0.readU32(table, base + 0x04),
            child: PFS0.readU32(table, base + 0x08),
            file: PFS0.readU32(table, base + 0x0C),
            name: try safeName(Array(table[(base + 0x18)..<(base + 0x18 + nameSize)]))
        )
    }

    private static func appendFiles(
        startingAt start: UInt32,
        into directory: String,
        fileTable: [UInt8],
        dataOffset: UInt64,
        imageLength: UInt64,
        visited: inout Set<UInt32>,
        nodes: inout Int,
        out: inout [Entry]
    ) throws {
        var offset = start
        while offset != entryEmpty {
            nodes += 1
            guard nodes <= nodeBudget else { throw Error.tooManyNodes(nodeBudget) }
            guard visited.insert(offset | 0x8000_0000).inserted else {
                throw Error.cycle("file entry at 0x\(String(offset, radix: 16))")
            }

            let base = Int(offset)
            guard base + 0x20 <= fileTable.count else {
                throw Error.badEntry("a file entry at 0x\(String(offset, radix: 16)) is outside the table")
            }
            let sibling = PFS0.readU32(fileTable, base + 0x04)
            let fileOffset = PFS0.readU64(fileTable, base + 0x08)
            let size = PFS0.readU64(fileTable, base + 0x10)
            let nameSize = Int(PFS0.readU32(fileTable, base + 0x1C))
            guard base + 0x20 + nameSize <= fileTable.count else {
                throw Error.badEntry("a file name at 0x\(String(offset, radix: 16)) runs past the table")
            }
            let name = try safeName(Array(fileTable[(base + 0x20)..<(base + 0x20 + nameSize)]))
            // Only the root directory entry has an empty name. A *file* with one
            // would resolve to its directory's own path, so writing it would clash
            // with that directory rather than produce a file.
            guard !name.isEmpty else {
                throw Error.badName("a file entry at 0x\(String(offset, radix: 16)) has no name")
            }

            let start = dataOffset.addingReportingOverflow(fileOffset)
            let end = start.partialValue.addingReportingOverflow(size)
            let path = join(directory, name)
            if start.overflow || end.overflow || end.partialValue > imageLength {
                throw Error.fileOutsideImage(path, start.overflow ? 0 : start.partialValue, size)
            }

            out.append(Entry(path: path, offset: start.partialValue, size: size))
            offset = sibling
        }
    }

    private static func checkTable(_ which: String, _ offset: UInt64, _ size: UInt64, _ imageLength: UInt64) throws {
        guard size <= UInt64(metadataCap) else { throw Error.metadataTooLarge(which, size) }
        guard offset <= imageLength, size <= imageLength - offset else {
            throw Error.metadataOutsideImage(which, offset, size)
        }
    }

    /// One path component appended to a directory path, with the separator hactool's
    /// `filepath_append` adds. An empty component (the root entry) changes nothing.
    private static func join(_ directory: String, _ name: String) -> String {
        guard !name.isEmpty else { return directory }
        guard !directory.isEmpty else { return name }
        return directory + "/" + name
    }

    /// A name from the image becomes part of a path on disk, so it is checked
    /// rather than trusted: no separators, no traversal, no control bytes.
    private static func safeName(_ bytes: [UInt8]) throws -> String {
        guard let name = String(bytes: bytes, encoding: .utf8) else {
            throw Error.badName("<not UTF-8>")
        }
        guard !name.isEmpty else { return "" }
        guard !name.contains("/"), !name.contains("\0") else { throw Error.badName(name) }
        guard name != ".", name != ".." else { throw Error.badName(name) }
        guard !name.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            throw Error.badName(name)
        }
        return name
    }
}
