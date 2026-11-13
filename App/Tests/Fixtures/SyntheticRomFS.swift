import Foundation
import CryptoKit

/// Builds a synthetic RomFS section with a real IVFC chain, so the reader can be
/// tested against content it did not itself describe.
///
/// The layout follows hactool's `ivfc.h` and `nca_process_ivfc_section`, and
/// switchbrew's `IntegrityMetaInfo`:
///
/// - Levels are laid out consecutively, because level *i*'s hash table **is**
///   level *i-1*'s data. So `logical_offset(i) = logical_offset(i-1) + size(i-1)`,
///   and level 5's offset is where the RomFS header starts.
/// - Each level hashes its data in blocks of `1 << block_size_log2` bytes, and the
///   last block is zero-padded to a whole block before hashing — the rule that
///   differs from HierarchicalSha256.
/// - The master hash at 0xC0 of the IVFC header is the hash of level 0's data.
/// - The section is padded to a whole 0x200-byte data unit, because a real NCA's
///   section length always is: switchbrew's FsEntry counts 0x200-byte blocks and
///   hactool's `media_to_real` multiplies that count by 0x200. The padding past
///   level 5's `hash_data_size` is covered by no hash, which is exactly how a real
///   section's tail behaves.
///
/// Nothing here is game content: the files are a few bytes of known text.
enum SyntheticRomFS {

    /// The IVFC header as it sits inside an NCA FS header, which is where the
    /// reader looks for it: switchbrew's `HashData` starts at fs_header + 0x8.
    static let fsHeaderOffset = 0x8

    struct Built {
        /// The whole section, padded to a 0x200-byte data unit, ready to be
        /// encrypted and placed after an NCA header.
        var section: [UInt8]
        /// The IVFC header alone, to be written at FS header +0x8.
        var ivfcHeader: [UInt8]
        /// Where the RomFS header sits inside the section.
        var romfsOffset: UInt64
        /// Every file the image holds, in the order hactool's walk reaches them.
        var files: [(path: String, bytes: [UInt8])]
        /// Every directory the image holds, deepest included, in walk order.
        var directories: [String]
        var blockSizeLog2: UInt32
        var levelSizes: [UInt64]
        /// The RomFS image's own length: what IVFC level 5 describes. Shorter than
        /// `section.count` unless the image happens to end on a data-unit boundary.
        var imageLength: UInt64
    }

    /// One file at the root, one inside a directory: enough to catch a reader that
    /// forgets the path separator between components.
    static let defaultFiles: [(path: String, bytes: [UInt8])] = [
        ("a.txt", Array("HELLO".utf8)),
        ("data/b.bin", [0x01, 0x02, 0x03])
    ]

    /// Builds a section.
    ///
    /// `files` may name paths at any depth, and `directories` may name directories
    /// that hold no files at all, which a real game has and which a walker that
    /// only follows file paths would miss.
    static func build(
        files requested: [(path: String, bytes: [UInt8])]? = nil,
        directories: [String] = [],
        blockSizeLog2: UInt32 = 9
    ) -> Built {
        let files = requested ?? defaultFiles
        let image = romfsImage(files: files, directories: directories)

        // Hash the levels bottom-up. Level 5 is the RomFS image itself.
        let blockSize = UInt64(1) << UInt64(blockSizeLog2)
        var sizes = [UInt64](repeating: 0, count: IVFC.maxLevels)
        sizes[IVFC.dataLevelIndex] = UInt64(image.count)
        for i in stride(from: IVFC.dataLevelIndex - 1, through: 0, by: -1) {
            let blocks = (sizes[i + 1] + blockSize - 1) / blockSize
            sizes[i] = blocks * 0x20
        }

        // Offsets follow from the sizes: level i's table is level i-1's data.
        var offsets = [UInt64](repeating: 0, count: IVFC.maxLevels)
        for i in 1..<IVFC.maxLevels { offsets[i] = offsets[i - 1] + sizes[i - 1] }
        let romfsOffset = offsets[IVFC.dataLevelIndex]
        let total = romfsOffset + UInt64(image.count)

        // A real section is a whole number of 0x200-byte data units, and AES-XTS
        // refuses anything else, so the fixture pads the way an NCA does.
        let sectionLength = SyntheticPackage.roundUp(Int(total), to: AESXTS.dataUnitSize)
        var section = [UInt8](repeating: 0, count: sectionLength)
        section.replaceSubrange(Int(romfsOffset)..<Int(total), with: image)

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
        // MaxLayers: the master-hash layer plus six levels = 7, as hacPack writes it
        // (`num_levels = 0x7`) and a real header carries. A literal, not a constant
        // from the parser: this file must not agree with the parser by construction.
        SyntheticPackage.put(&ivfc, 0x0C, SyntheticPackage.u32(7))
        for i in 0..<IVFC.maxLevels {
            let base = 0x10 + i * 0x18
            SyntheticPackage.put(&ivfc, base, SyntheticPackage.u64(offsets[i]))
            SyntheticPackage.put(&ivfc, base + 8, SyntheticPackage.u64(sizes[i]))
            SyntheticPackage.put(&ivfc, base + 0x10, SyntheticPackage.u32(blockSizeLog2))
        }
        SyntheticPackage.put(&ivfc, 0xC0, masterHash)

        let listing = walk(files: files, directories: directories)
        return Built(
            section: section,
            ivfcHeader: ivfc,
            romfsOffset: romfsOffset,
            files: listing.files,
            directories: listing.directories,
            blockSizeLog2: blockSizeLog2,
            levelSizes: sizes,
            imageLength: UInt64(image.count)
        )
    }

    // MARK: - The filesystem

    /// The directory tree a file list and a directory list describe.
    ///
    /// Children are held by index rather than by reference: a tree built from
    /// indices cannot accidentally keep itself alive, and an off-by-one shows up
    /// as a missing entry rather than a crash inside the fixture.
    struct Tree {
        struct Directory {
            var name: String
            var parent: Int?
            var children: [Int] = []
            var files: [(name: String, bytes: [UInt8])] = []
        }

        var directories: [Directory] = [Directory(name: "")]
        private var index: [String: Int] = ["": 0]

        init(files: [(path: String, bytes: [UInt8])], extraDirectories: [String]) {
            for path in extraDirectories { _ = directory(at: path) }
            for file in files {
                let parts = file.path.split(separator: "/").map(String.init)
                guard let name = parts.last, !name.isEmpty else { continue }
                let parent = directory(at: parts.dropLast().joined(separator: "/"))
                directories[parent].files.append((name, file.bytes))
            }
        }

        /// The directory at `path`, creating every missing component.
        mutating func directory(at path: String) -> Int {
            if let found = index[path] { return found }
            var current = 0
            var walked = ""
            for part in path.split(separator: "/").map(String.init) {
                walked = walked.isEmpty ? part : walked + "/" + part
                if let found = index[walked] {
                    current = found
                    continue
                }
                directories.append(Directory(name: part, parent: current))
                let created = directories.count - 1
                directories[current].children.append(created)
                index[walked] = created
                current = created
            }
            return current
        }

        /// Directories in the order hactool's walk reaches them: a directory, then
        /// its children, then its siblings.
        var preorder: [Int] {
            var out: [Int] = []
            func visit(_ node: Int) {
                out.append(node)
                for child in directories[node].children { visit(child) }
            }
            visit(0)
            return out
        }

        /// The next sibling of a directory, or nil for the last one.
        func nextSibling(of node: Int) -> Int? {
            guard let parent = directories[node].parent,
                  let position = directories[parent].children.firstIndex(of: node),
                  position + 1 < directories[parent].children.count
            else { return nil }
            return directories[parent].children[position + 1]
        }

        /// Every file path and directory path, in hactool's walk order.
        func listing() -> (files: [(path: String, bytes: [UInt8])], directories: [String]) {
            var files: [(path: String, bytes: [UInt8])] = []
            var dirs: [String] = []
            func visit(_ node: Int, _ path: String) {
                for file in directories[node].files {
                    files.append((path.isEmpty ? file.name : path + "/" + file.name, file.bytes))
                }
                for child in directories[node].children {
                    let name = directories[child].name
                    let childPath = path.isEmpty ? name : path + "/" + name
                    dirs.append(childPath)
                    visit(child, childPath)
                }
            }
            visit(0, "")
            return (files, dirs)
        }
    }

    /// The file list and directory list a set of paths describes, in walk order.
    static func walk(
        files: [(path: String, bytes: [UInt8])],
        directories: [String] = []
    ) -> (files: [(path: String, bytes: [UInt8])], directories: [String]) {
        Tree(files: files, extraDirectories: directories).listing()
    }

    /// A structurally correct RomFS: header, hash tables, metadata, then the data.
    static func romfsImage(
        files: [(path: String, bytes: [UInt8])],
        directories extraDirectories: [String] = []
    ) -> [UInt8] {
        let tree = Tree(files: files, extraDirectories: extraDirectories)
        let order = tree.preorder

        // Every directory entry's offset, so the links between them can be written
        // as offsets rather than guessed at.
        var dirOffsets = [Int](repeating: 0, count: tree.directories.count)
        var cursor = 0
        for node in order {
            dirOffsets[node] = cursor
            cursor += 0x18 + tree.directories[node].name.utf8.count
        }
        var dirMeta = [UInt8](repeating: 0, count: cursor)

        for node in order {
            let directory = tree.directories[node]
            let at = dirOffsets[node]
            let parent = directory.parent.map { dirOffsets[$0] } ?? Int(PFS0EntryEmpty)
            let sibling = tree.nextSibling(of: node).map { dirOffsets[$0] } ?? Int(PFS0EntryEmpty)
            let child = directory.children.first.map { dirOffsets[$0] } ?? Int(PFS0EntryEmpty)

            // The first file entry's offset is not known until the file table is
            // laid out, so it is patched in below.
            SyntheticPackage.put(&dirMeta, at + 0x00, SyntheticPackage.u32(UInt32(truncatingIfNeeded: parent)))
            SyntheticPackage.put(&dirMeta, at + 0x04, SyntheticPackage.u32(UInt32(truncatingIfNeeded: sibling)))
            SyntheticPackage.put(&dirMeta, at + 0x08, SyntheticPackage.u32(UInt32(truncatingIfNeeded: child)))
            SyntheticPackage.put(&dirMeta, at + 0x0C, SyntheticPackage.u32(PFS0EntryEmpty))
            SyntheticPackage.put(&dirMeta, at + 0x14, SyntheticPackage.u32(UInt32(directory.name.utf8.count)))
            SyntheticPackage.put(&dirMeta, at + 0x18, Array(directory.name.utf8))
        }

        // File entries, chained by sibling within each directory.
        var fileMeta: [UInt8] = []
        var data: [UInt8] = []
        for node in order {
            let at = dirOffsets[node]
            var offsets: [Int] = []
            for file in tree.directories[node].files {
                offsets.append(fileMeta.count)
                var entry = [UInt8](repeating: 0, count: 0x20)
                SyntheticPackage.put(&entry, 0x00, SyntheticPackage.u32(UInt32(at)))
                SyntheticPackage.put(&entry, 0x04, SyntheticPackage.u32(PFS0EntryEmpty))
                SyntheticPackage.put(&entry, 0x08, SyntheticPackage.u64(UInt64(data.count)))
                SyntheticPackage.put(&entry, 0x10, SyntheticPackage.u64(UInt64(file.bytes.count)))
                SyntheticPackage.put(&entry, 0x1C, SyntheticPackage.u32(UInt32(file.name.utf8.count)))
                entry.append(contentsOf: Array(file.name.utf8))
                fileMeta.append(contentsOf: entry)
                data.append(contentsOf: file.bytes)
            }
            for (position, offset) in offsets.enumerated() {
                let sibling = position + 1 < offsets.count ? UInt32(offsets[position + 1]) : PFS0EntryEmpty
                SyntheticPackage.put(&fileMeta, offset + 0x04, SyntheticPackage.u32(sibling))
            }
            if let first = offsets.first {
                SyntheticPackage.put(&dirMeta, at + 0x0C, SyntheticPackage.u32(UInt32(first)))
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


// MARK: - A whole package, for the extractor

/// A synthetic NSP holding one Program NCA whose RomFS section is an image this
/// fixture built.
///
/// The extractor's job starts before the section: it has to find the Program NCA,
/// read its FS header, derive the section key from the key area and only then reach
/// the IVFC chain. A test that hands it a `SectionReader` skips all of that, so
/// this builds the whole path — NSP container, encrypted NCA header, encrypted key
/// area, encrypted section — from the same primitives the reader decrypts with.
///
/// Every key here is a test value. Nothing in this file is a real key, a real NCA
/// or any part of a game.
extension SyntheticRomFS {

    struct NCABuilt {
        var nsp: [UInt8]
        /// A `prod.keys` body that opens this package, in the format `KeySet` reads.
        var keyText: String
        var built: Built
        var sectionIndex: Int
        /// Where the RomFS section starts inside the NCA, in bytes.
        var sectionOffsetInNCA: Int
        var sectionLength: UInt64
    }

    /// Test key material, distinct per role so a mix-up shows up as a failed hash
    /// rather than as a test that passes for the wrong reason.
    ///
    /// Computed rather than stored: a Swift extension cannot add a stored property,
    /// and these belong beside the code that builds the package.
    static var headerKey: [UInt8] { Array(0..<32).map { UInt8(0x40 &+ $0) } }
    static var areaKey: [UInt8] { Array(0..<16).map { UInt8(0x80 &+ $0) } }
    static var sectionKey: [UInt8] { Array(0..<32).map { UInt8(0x20 &+ $0) } }

    /// Builds the section, wraps it in an IVFC-described RomFS FS header, encrypts
    /// the key area and the header, and puts the NCA in an NSP.
    static func buildNSP(
        files: [(path: String, bytes: [UInt8])]? = nil,
        directories: [String] = [],
        blockSizeLog2: UInt32 = 9
    ) throws -> NCABuilt {
        let built = build(files: files, directories: directories, blockSizeLog2: blockSizeLog2)

        // Key area: four AES-ECB blocks. An XTS section key is entries 0+1; the
        // other two are decoys, so a reader that picked the wrong entry fails.
        var area = [UInt8](repeating: 0, count: 0x40)
        area.replaceSubrange(0x00..<0x20, with: sectionKey)
        area.replaceSubrange(0x20..<0x30, with: [UInt8](repeating: 0x6B, count: 0x10))
        area.replaceSubrange(0x30..<0x40, with: [UInt8](repeating: 0x6C, count: 0x10))
        var keyArea: [UInt8] = []
        for block in 0..<4 {
            keyArea.append(contentsOf: try AESXTS.ECB.encryptBlock(
                Array(area[(block * 16)..<(block * 16 + 16)]), key: areaKey
            ))
        }

        // The section, encrypted as an NCA stores it: AES-XTS, sectors counted from
        // the section's own start.
        let section = try AESXTS.encrypt(built.section, key: sectionKey, startSector: 0)
        let header = try AESXTS.encrypt(
            romFSHeader(sectionLength: UInt64(section.count), ivfc: built.ivfcHeader, keyArea: keyArea),
            key: headerKey,
            startSector: 0
        )

        var nca = header
        nca.append(contentsOf: section)

        return NCABuilt(
            nsp: SyntheticPackage.makePFS0(files: [("romfs.nca", nca)]),
            keyText: "header_key = \(SyntheticPackage.hex(headerKey))\n"
                + "key_area_key_application_00 = \(SyntheticPackage.hex(areaKey))\n",
            built: built,
            sectionIndex: 0,
            sectionOffsetInNCA: 0xC00,
            sectionLength: UInt64(section.count)
        )
    }

    /// A 0xC00 NCA header whose section 0 is RomFS.
    ///
    /// The two bytes hactool tests in `nca_process` are partition type (0, RomFS)
    /// and filesystem type (3, the IVFC-wrapped RomFS); the FS header's own IVFC
    /// structure starts at +0x8, which is where `IVFC.parse(fsHeader:)` looks.
    private static func romFSHeader(sectionLength: UInt64, ivfc: [UInt8], keyArea: [UInt8]) -> [UInt8] {
        var h = [UInt8](repeating: 0, count: 0xC00)

        SyntheticPackage.put(&h, 0x200, Array("NCA3".utf8))
        h[0x204] = 0                                    // distribution: download
        h[0x205] = 0                                    // content type: Program
        h[0x206] = 0                                    // key generation old
        h[0x207] = 0                                    // key area index: application
        SyntheticPackage.put(&h, 0x208, SyntheticPackage.u64(0xC00 + sectionLength))
        SyntheticPackage.put(&h, 0x210, SyntheticPackage.u64(0x0100_0000_0000_0002))
        h[0x220] = 1                                    // key generation: revision 0

        // Section entries count 0x200-byte blocks from the start of the NCA.
        SyntheticPackage.put(&h, 0x240, SyntheticPackage.u32(UInt32(0xC00 / 0x200)))
        SyntheticPackage.put(
            &h, 0x244, SyntheticPackage.u32(UInt32((0xC00 + sectionLength) / 0x200))
        )
        SyntheticPackage.put(&h, 0x300, keyArea)

        let base = 0x400
        SyntheticPackage.put(&h, base, [0x02, 0x00])    // FS header version 2
        h[base + 0x2] = 0                               // partition type: RomFS
        h[base + 0x3] = 3                               // filesystem type: RomFS
        h[base + 0x4] = 2                               // encryption: AES-XTS
        SyntheticPackage.put(&h, base + 0x8, ivfc)
        return h
    }
}
