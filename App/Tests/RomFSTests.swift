import XCTest
import CryptoKit
import Foundation

/// Tests for the RomFS path: IVFC parsing and verification, the RomFS filesystem
/// walk, and the streaming section reader.
///
/// The fixture (`SyntheticRomFS`) builds a real IVFC chain and a real RomFS
/// metadata tree, so a pass means the reader reproduced content it did not
/// describe. It is still synthetic content: no game dump has been read here.
///
/// The layout rules these tests pin were taken from hactool's `nca.c`
/// (`nca_process_ivfc_section`, `nca_section_check_external_hash_table`,
/// `nca_section_fseek`) and `ivfc.h`, not from this project's own comments.
final class RomFSTests: XCTestCase {

    private var directory: URL!

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("SwitchForgeRomFS-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    // MARK: - Helpers

    /// A reader over the built section, as if it were a whole file.
    private func sectionReader(
        for built: SyntheticRomFS.Built,
        key: [UInt8] = [UInt8](repeating: 0x11, count: 32),
        encryptionType: UInt8 = 2
    ) throws -> (FileRangeReader, SectionReader) {
        let url = directory.appendingPathComponent("section-\(UUID().uuidString).bin")
        try Data(built.section).write(to: url)
        let reader = try FileRangeReader(url: url)
        let section = try SectionReader(
            reader: reader,
            sectionOffset: 0,
            sectionLength: UInt64(built.section.count),
            key: key,
            ctrValue: 0x0102_0304_0506_0708,
            encryptionType: encryptionType,
            ncaBaseOffset: 0   // the section is its own file here
        )
        return (reader, section)
    }

    /// Encrypts the fixture's section the way an NCA stores it.
    private func encrypted(_ plain: [UInt8], key: [UInt8]) throws -> [UInt8] {
        try AESXTS.encrypt(plain, key: key, startSector: 0)
    }

    /// A section reader over an unencrypted section holding `image`, for the
    /// metadata tests that do not need a cipher in the way.
    private func plainSection(
        image: [UInt8],
        romfsOffset: UInt64,
        name: String
    ) throws -> (FileRangeReader, SectionReader) {
        var section = [UInt8](repeating: 0, count: Int(romfsOffset) + image.count)
        section.replaceSubrange(Int(romfsOffset)..<section.count, with: image)
        let url = directory.appendingPathComponent("\(name).bin")
        try Data(section).write(to: url)
        let reader = try FileRangeReader(url: url)
        let sr = try SectionReader(
            reader: reader, sectionOffset: 0, sectionLength: UInt64(section.count),
            key: [], ctrValue: 0, encryptionType: 1, ncaBaseOffset: 0
        )
        return (reader, sr)
    }

    // MARK: - The IVFC header

    func testIVFCHeaderParsesFromTheFSHeaderAtItsRealOffset() throws {
        let built = SyntheticRomFS.build()
        var fsHeader = [UInt8](repeating: 0xEE, count: 0x200)
        SyntheticPackage.put(&fsHeader, 0x8, built.ivfcHeader)

        let ivfc = try IVFC.parse(fsHeader: fsHeader)
        XCTAssertEqual(ivfc.masterHash.count, 0x20)
        XCTAssertEqual(ivfc.layerCount, 7, "MaxLayers counts the master hash plus six levels")
        XCTAssertEqual(ivfc.levels.count, 6, "and there are still six level records")
        XCTAssertEqual(ivfc.romfsOffset, built.romfsOffset)
        for i in 0..<IVFC.maxLevels {
            XCTAssertEqual(ivfc.levels[i].hashDataSize, built.levelSizes[i], "level \(i) size")
        }
    }

    /// The level's block size field is a log2 shift. Treating it as a byte count
    /// would ask for a 9-byte block; this pins the shift.
    func testIVFCBlockSizeIsALog2Shift() throws {
        let built = SyntheticRomFS.build(blockSizeLog2: 9)
        let ivfc = try IVFC.parse(built.ivfcHeader)
        XCTAssertEqual(ivfc.levels[0].blockSize, 512)
        XCTAssertEqual(ivfc.levels[5].blockSize, 512)

        let other = SyntheticRomFS.build(blockSizeLog2: 12)
        XCTAssertEqual(try IVFC.parse(other.ivfcHeader).levels[0].blockSize, 4096)
    }

    func testSomethingThatIsNotIVFCIsRefused() {
        XCTAssertThrowsError(try IVFC.parse([UInt8](repeating: 0, count: 0xE0))) { error in
            guard case IVFC.Error.notIVFC = error else {
                return XCTFail("expected notIVFC, got \(error)")
            }
        }
    }

    func testATooShortIVFCHeaderIsRefused() {
        XCTAssertThrowsError(try IVFC.parse([UInt8](repeating: 0, count: 0x10))) { error in
            guard case IVFC.Error.tooShort = error else {
                return XCTFail("expected tooShort, got \(error)")
            }
        }
    }

    /// hactool walks `IVFC_MAX_LEVEL` records and ignores the field at 0x0C. This
    /// reader checks it as a layer count (7), so a header that declares another
    /// count describes a layout it has not been checked against and is refused.
    /// `IVFCHeaderTests` covers the full set of values.
    func testADeclaredLayerCountOtherThanSevenIsRefused() throws {
        var header = SyntheticRomFS.build().ivfcHeader
        SyntheticPackage.put(&header, 0x0C, SyntheticPackage.u32(5))

        XCTAssertThrowsError(try IVFC.parse(header)) { error in
            guard case IVFC.Error.unsupportedLayerCount(let count) = error else {
                return XCTFail("expected unsupportedLayerCount, got \(error)")
            }
            XCTAssertEqual(count, 5)
        }
    }

    /// The master hash is a SHA-256 and the header says so. Anything else is a
    /// variant whose master hash this reader would compare 32 bytes of.
    func testAMasterHashSizeOtherThan32IsRefused() throws {
        var header = SyntheticRomFS.build().ivfcHeader
        SyntheticPackage.put(&header, 0x08, SyntheticPackage.u32(0x10))

        XCTAssertThrowsError(try IVFC.parse(header)) { error in
            guard case IVFC.Error.badMasterHashSize(let size) = error else {
                return XCTFail("expected badMasterHashSize, got \(error)")
            }
            XCTAssertEqual(size, 0x10)
        }
    }

    // MARK: - IVFC verification

    /// The whole chain over an unencrypted section, level by level.
    func testEveryIVFCLevelVerifies() throws {
        let built = SyntheticRomFS.build()
        let (reader, section) = try sectionReader(for: built, encryptionType: 1)
        defer { reader.close() }

        let ivfc = try IVFC.parse(built.ivfcHeader)
        let reports = try IVFC.verify(section: section, header: ivfc)
        XCTAssertEqual(reports.count, IVFC.maxLevels)

        let blockSize = UInt64(1) << UInt64(built.blockSizeLog2)
        let expectedBlocks = built.levelSizes.reduce(0) { sum, size in
            sum + Int((size + blockSize - 1) / blockSize)
        }
        XCTAssertEqual(reports.reduce(0) { $0 + $1.blocks }, expectedBlocks)
        XCTAssertEqual(reports.last?.dataSize, built.imageLength)
        XCTAssertEqual(reports.last?.dataOffset, built.romfsOffset)
    }

    /// The master hash alone is enough to tell a right key from a wrong one, and
    /// it must be cheaper than the whole chain.
    func testTheMasterHashAloneRejectsAWrongKey() throws {
        let built = SyntheticRomFS.build()
        let key = [UInt8](repeating: 0x11, count: 32)
        let ciphertext = try encrypted(built.section, key: key)

        let url = directory.appendingPathComponent("wrongkey.bin")
        try Data(ciphertext).write(to: url)
        let reader = try FileRangeReader(url: url)
        defer { reader.close() }

        let wrong = try SectionReader(
            reader: reader, sectionOffset: 0, sectionLength: UInt64(ciphertext.count),
            key: [UInt8](repeating: 0x22, count: 32), ctrValue: 0, encryptionType: 2, ncaBaseOffset: 0
        )
        let ivfc = try IVFC.parse(built.ivfcHeader)
        XCTAssertThrowsError(try IVFC.verify(section: wrong, header: ivfc, through: 1)) { error in
            guard case IVFC.Error.masterHashMismatch = error else {
                return XCTFail("expected masterHashMismatch, got \(error)")
            }
        }
    }

    /// A single damaged byte inside a level must be caught, and must name the level
    /// rather than only "the section is bad".
    func testADamagedBlockIsCaughtAndNamed() throws {
        var built = SyntheticRomFS.build()
        let ivfc = try IVFC.parse(built.ivfcHeader)
        // The RomFS header lives at the last level's offset; damage a byte of it.
        let at = Int(ivfc.romfsOffset)
        built.section[at] ^= 0xFF

        let (reader, section) = try sectionReader(for: built, encryptionType: 1)
        defer { reader.close() }

        XCTAssertThrowsError(try IVFC.verify(section: section, header: ivfc)) { error in
            guard case IVFC.Error.levelMismatch(let level, _, _, _) = error else {
                return XCTFail("expected levelMismatch, got \(error)")
            }
            XCTAssertEqual(level, IVFC.dataLevelIndex, "the damaged level is the RomFS data itself")
        }
    }

    /// Damage in the middle of the chain is attributed to the level that owns those
    /// bytes, not to the data at the end. Level 3's data is level 4's hash table, so
    /// a byte changed at its start is level 3's block that no longer matches level 2.
    func testDamageInAMiddleLevelNamesThatLevel() throws {
        var built = SyntheticRomFS.build()
        let ivfc = try IVFC.parse(built.ivfcHeader)
        let at = Int(ivfc.levels[3].logicalOffset)
        XCTAssertLessThan(at, built.section.count)
        built.section[at] ^= 0xFF

        let (reader, section) = try sectionReader(for: built, encryptionType: 1)
        defer { reader.close() }

        XCTAssertThrowsError(try IVFC.verify(section: section, header: ivfc)) { error in
            guard case IVFC.Error.levelMismatch(let level, _, _, _) = error else {
                return XCTFail("expected levelMismatch, got \(error)")
            }
            XCTAssertEqual(level, 3)
        }
    }

    /// A block-size field that does not describe a usable block is refused before
    /// anything is read with it: hactool's `1 << block_size` on a hostile value
    /// would ask for an absurd buffer.
    func testAnUnusableBlockSizeIsRefused() throws {
        var header = SyntheticRomFS.build().ivfcHeader
        // Level 0's block-size field sits at 0x10 + 0x10.
        SyntheticPackage.put(&header, 0x20, SyntheticPackage.u32(0))
        let ivfc = try IVFC.parse(header)

        let built = SyntheticRomFS.build()
        let (reader, section) = try sectionReader(for: built, encryptionType: 1)
        defer { reader.close() }

        XCTAssertThrowsError(try IVFC.verify(section: section, header: ivfc)) { error in
            guard case IVFC.Error.badLevel(let index, _) = error else {
                return XCTFail("expected badLevel, got \(error)")
            }
            XCTAssertEqual(index, 0)
        }
    }

    /// The rule that differs from HierarchicalSha256: IVFC hashes the final short
    /// block zero-padded to a whole block. This test would fail against a reader
    /// that hashed only the real bytes.
    func testFinalShortBlockIsHashedWithZeroPadding() throws {
        let built = SyntheticRomFS.build(blockSizeLog2: 9)
        let (reader, section) = try sectionReader(for: built, encryptionType: 1)
        defer { reader.close() }

        let ivfc = try IVFC.parse(built.ivfcHeader)
        let level = ivfc.levels[IVFC.dataLevelIndex]
        let blockSize = level.blockSize
        let lastStart = (level.hashDataSize / blockSize) * blockSize
        let lastLength = Int(level.hashDataSize - lastStart)

        // Recompute the hash both ways and show only the padded one matches.
        var real = try section.read(offset: level.logicalOffset + lastStart, length: lastLength)
        let realHash = Array(SHA256.hash(data: Data(real)))
        real.append(contentsOf: [UInt8](repeating: 0, count: Int(blockSize) - lastLength))
        let paddedHash = Array(SHA256.hash(data: Data(real)))

        // The hash table is level 4's data; the last entry covers this block.
        let previous = ivfc.levels[IVFC.dataLevelIndex - 1]
        let blocks = Int((level.hashDataSize + blockSize - 1) / blockSize)
        let table = try section.read(offset: previous.logicalOffset, length: blocks * 0x20)
        let expected = Array(table[((blocks - 1) * 0x20)..<(blocks * 0x20)])

        XCTAssertTrue(
            lastLength < Int(blockSize),
            "the fixture's final block must be short for this test to mean anything"
        )
        XCTAssertNotEqual(realHash, paddedHash, "a short block must hash differently once padded")
        XCTAssertEqual(paddedHash, expected, "IVFC hashes the zero-padded block")
    }

    // MARK: - The RomFS filesystem

    func testRomFSEntriesAreWalkedWithTheirPaths() throws {
        let built = SyntheticRomFS.build()
        let (reader, section) = try sectionReader(for: built, encryptionType: 1)
        defer { reader.close() }

        let ivfc = try IVFC.parse(built.ivfcHeader)
        let entries = try RomFS.entries(
            section: section,
            romfsOffset: ivfc.romfsOffset,
            imageLength: ivfc.levels[IVFC.dataLevelIndex].hashDataSize
        )

        XCTAssertEqual(Set(entries.map { $0.path }), ["a.txt", "data/b.bin"])
        let a = try XCTUnwrap(entries.first { $0.path == "a.txt" })
        XCTAssertEqual(a.size, 5)
        let b = try XCTUnwrap(entries.first { $0.path == "data/b.bin" })
        XCTAssertEqual(b.size, 3)
    }

    /// The path bug this project already had once: `data/b.bin` written as
    /// `datab.bin`. Three levels deep, with siblings at every level, is what a
    /// single-directory fixture cannot catch.
    func testNestedDirectoriesKeepEverySeparator() throws {
        let files: [(path: String, bytes: [UInt8])] = [
            ("a.txt", Array("A".utf8)),
            ("data/b.bin", [0x01, 0x02, 0x03]),
            ("data/sub/c.txt", Array("CCC".utf8)),
            ("data/sub/deep/d.bin", Array("DDDD".utf8)),
            ("other/e.bin", [0x09])
        ]
        let built = SyntheticRomFS.build(files: files)
        let (reader, section) = try sectionReader(for: built, encryptionType: 1)
        defer { reader.close() }

        let ivfc = try IVFC.parse(built.ivfcHeader)
        let entries = try RomFS.entries(
            section: section,
            romfsOffset: ivfc.romfsOffset,
            imageLength: built.imageLength
        )

        XCTAssertEqual(
            Set(entries.map { $0.path }),
            ["a.txt", "data/b.bin", "data/sub/c.txt", "data/sub/deep/d.bin", "other/e.bin"]
        )
        for file in files {
            let entry = try XCTUnwrap(entries.first { $0.path == file.path }, file.path)
            XCTAssertEqual(entry.size, UInt64(file.bytes.count), file.path)
        }
    }

    /// A directory that holds nothing is still a directory entry. It must not
    /// appear as a file, and it must not stop the walk reaching its siblings.
    func testAnEmptyDirectoryHoldsNoFilesAndDoesNotStopTheWalk() throws {
        let files: [(path: String, bytes: [UInt8])] = [
            ("first.txt", Array("1".utf8)),
            ("last.txt", Array("2".utf8))
        ]
        let built = SyntheticRomFS.build(files: files, directories: ["empty", "empty/deeper"])
        XCTAssertEqual(Set(built.directories), ["empty", "empty/deeper"])

        let (reader, section) = try sectionReader(for: built, encryptionType: 1)
        defer { reader.close() }

        let ivfc = try IVFC.parse(built.ivfcHeader)
        let entries = try RomFS.entries(
            section: section, romfsOffset: ivfc.romfsOffset, imageLength: built.imageLength
        )
        XCTAssertEqual(Set(entries.map { $0.path }), ["first.txt", "last.txt"])
    }

    /// A zero-length file is legal and common. It must be reported with a size of
    /// zero rather than dropped or treated as an error.
    func testAnEmptyFileHasZeroLength() throws {
        let built = SyntheticRomFS.build(files: [("empty.dat", []), ("full.dat", [0x2A])])
        let (reader, section) = try sectionReader(for: built, encryptionType: 1)
        defer { reader.close() }

        let ivfc = try IVFC.parse(built.ivfcHeader)
        let entries = try RomFS.entries(
            section: section, romfsOffset: ivfc.romfsOffset, imageLength: built.imageLength
        )
        let empty = try XCTUnwrap(entries.first { $0.path == "empty.dat" })
        XCTAssertEqual(empty.size, 0)
        let full = try XCTUnwrap(entries.first { $0.path == "full.dat" })
        XCTAssertEqual(full.size, 1)
    }

    /// A file whose offset and size lie past the image is reported, not read.
    func testAFileOutsideTheImageIsRefused() throws {
        let built = SyntheticRomFS.build()
        var image = SyntheticRomFS.romfsImage(files: built.files)
        let fileMetaOffset = Int(PFS0.readU64(image, 0x38))
        SyntheticPackage.put(&image, fileMetaOffset + 0x10, SyntheticPackage.u64(0xFFFF_FFFF))

        let (reader, section) = try plainSection(
            image: image, romfsOffset: built.romfsOffset, name: "badromfs"
        )
        defer { reader.close() }

        XCTAssertThrowsError(try RomFS.entries(
            section: section, romfsOffset: built.romfsOffset, imageLength: UInt64(image.count)
        )) { error in
            guard case RomFS.Error.fileOutsideImage = error else {
                return XCTFail("expected fileOutsideImage, got \(error)")
            }
        }
    }

    /// A name that would escape the output folder is refused rather than written.
    func testATraversingNameIsRefused() throws {
        let built = SyntheticRomFS.build()
        var image = SyntheticRomFS.romfsImage(files: [("..", [1])])
        let fileMetaOffset = Int(PFS0.readU64(image, 0x38))
        // Rename the file entry to "..".
        SyntheticPackage.put(&image, fileMetaOffset + 0x1C, SyntheticPackage.u32(2))
        SyntheticPackage.put(&image, fileMetaOffset + 0x20, Array("..".utf8))

        let (reader, section) = try plainSection(
            image: image, romfsOffset: built.romfsOffset, name: "traverse"
        )
        defer { reader.close() }

        XCTAssertThrowsError(try RomFS.entries(
            section: section, romfsOffset: built.romfsOffset, imageLength: UInt64(image.count)
        )) { error in
            guard case RomFS.Error.badName = error else {
                return XCTFail("expected badName, got \(error)")
            }
        }
    }

    /// A directory whose `child` points back at the root would loop forever in a
    /// recursive walker. The walk is bounded, so this must be reported.
    func testADirectoryCycleIsRefused() throws {
        let built = SyntheticRomFS.build(files: [("a.txt", [1]), ("data/b.bin", [2])])
        var image = SyntheticRomFS.romfsImage(files: built.files)
        let dirMetaOffset = Int(PFS0.readU64(image, 0x18))
        // The root's child is the first subdirectory; point it back at the root.
        SyntheticPackage.put(&image, dirMetaOffset + 0x08, SyntheticPackage.u32(0))

        let (reader, section) = try plainSection(
            image: image, romfsOffset: built.romfsOffset, name: "cycle"
        )
        defer { reader.close() }

        XCTAssertThrowsError(try RomFS.entries(
            section: section, romfsOffset: built.romfsOffset, imageLength: UInt64(image.count)
        )) { error in
            guard case RomFS.Error.cycle = error else {
                return XCTFail("expected cycle, got \(error)")
            }
        }
    }

    /// A metadata table that claims more bytes than the image holds is refused
    /// before it is read, rather than being read from whatever follows.
    func testAMetadataTableOutsideTheImageIsRefused() throws {
        let built = SyntheticRomFS.build()
        var image = SyntheticRomFS.romfsImage(files: built.files)
        // dir_meta_table_size, at header +0x20.
        SyntheticPackage.put(&image, 0x20, SyntheticPackage.u64(UInt64(image.count)))

        let (reader, section) = try plainSection(
            image: image, romfsOffset: built.romfsOffset, name: "badtable"
        )
        defer { reader.close() }

        XCTAssertThrowsError(try RomFS.entries(
            section: section, romfsOffset: built.romfsOffset, imageLength: UInt64(image.count)
        )) { error in
            guard case RomFS.Error.metadataOutsideImage = error else {
                return XCTFail("expected metadataOutsideImage, got \(error)")
            }
        }
    }

    /// A header that is not 0x50 bytes describes a RomFS this reader has not been
    /// checked against, and hactool refuses it too.
    func testAWrongRomFSHeaderSizeIsRefused() throws {
        let built = SyntheticRomFS.build()
        var image = SyntheticRomFS.romfsImage(files: built.files)
        SyntheticPackage.put(&image, 0x00, SyntheticPackage.u64(0x60))

        let (reader, section) = try plainSection(
            image: image, romfsOffset: built.romfsOffset, name: "badheader"
        )
        defer { reader.close() }

        XCTAssertThrowsError(try RomFS.entries(
            section: section, romfsOffset: built.romfsOffset, imageLength: UInt64(image.count)
        )) { error in
            guard case RomFS.Error.badHeaderSize = error else {
                return XCTFail("expected badHeaderSize, got \(error)")
            }
        }
    }

    // MARK: - The section reader

    /// Reads that straddle a data unit boundary must be identical to reading the
    /// whole thing at once, which is what a naive implementation gets wrong.
    func testSectionReaderMatchesAWholeBufferReadAcrossDataUnits() throws {
        let key = Array(0..<32).map { UInt8(0x40 &+ $0) }
        let plain = (0..<(0x200 * 4)).map { UInt8($0 & 0xFF) }
        let ciphertext = try encrypted(plain, key: key)

        let url = directory.appendingPathComponent("units.bin")
        try Data(ciphertext).write(to: url)
        let reader = try FileRangeReader(url: url)
        defer { reader.close() }
        let section = try SectionReader(
            reader: reader, sectionOffset: 0, sectionLength: UInt64(ciphertext.count),
            key: key, ctrValue: 0, encryptionType: 2, ncaBaseOffset: 0
        )

        for offset in [0, 1, 0x1FF, 0x200, 0x2AB, 0x3FF] as [UInt64] {
            for length in [1, 16, 0x100, 0x300] {
                let want = min(length, plain.count - Int(offset))
                XCTAssertEqual(
                    try section.read(offset: offset, length: want),
                    Array(plain[Int(offset)..<(Int(offset) + want)]),
                    "offset 0x\(String(offset, radix: 16)), length \(want)"
                )
            }
        }
    }

    /// A section whose length is not a whole number of 0x200-byte data units still
    /// has a final partial unit, decrypted with the tweak its own sector number
    /// gives. Reading it must not be refused, and must match.
    func testSectionReaderHandlesAPartialFinalDataUnit() throws {
        let key = Array(0..<32).map { UInt8(0x60 &+ $0) }
        let plain = (0..<(0x200 + 0x30)).map { UInt8($0 & 0xFF) }
        let ciphertext = try encrypted(plain, key: key)

        let url = directory.appendingPathComponent("partial.bin")
        try Data(ciphertext).write(to: url)
        let reader = try FileRangeReader(url: url)
        defer { reader.close() }
        let section = try SectionReader(
            reader: reader, sectionOffset: 0, sectionLength: UInt64(ciphertext.count),
            key: key, ctrValue: 0, encryptionType: 2, ncaBaseOffset: 0
        )

        XCTAssertEqual(try section.read(offset: 0x200, length: 0x30), Array(plain[0x200..<0x230]))
        XCTAssertEqual(try section.read(offset: 0x1F0, length: 0x30), Array(plain[0x1F0..<0x220]))
    }

    /// An XTS section's tweak counts data units from the **section's** start, not
    /// from the start of the file, so a section placed at 0x1000 uses sector 0 for
    /// its first data unit. hactool's `nca_section_fseek` sets
    /// `sector_num = offset / sector_size` from the section-relative offset.
    ///
    /// This is the exact failure that stopped the first real-device test: the NCA
    /// header decrypted to `3E D1 10 D8` instead of `NCA3`, because the tweak was
    /// built from the file position. The negative case is pinned too — the same
    /// plaintext numbered from the file offset must produce different ciphertext,
    /// or this test would pass whichever numbering the reader used.
    func testSectionReaderNumbersXTSSectorsFromTheSectionNotTheFile() throws {
        let key = Array(0..<32).map { UInt8(0x70 &+ $0) }
        let sectionStart: UInt64 = 0x1000
        let plain = (0..<(0x200 * 2)).map { UInt8($0 & 0xFF) }

        let ciphertext = try AESXTS.encrypt(plain, key: key, startSector: 0)
        let numberedFromFile = try AESXTS.encrypt(
            plain, key: key, startSector: sectionStart / UInt64(AESXTS.dataUnitSize)
        )
        XCTAssertNotEqual(
            ciphertext, numberedFromFile,
            "numbering from the file offset must change the bytes, or this proves nothing"
        )

        let url = directory.appendingPathComponent("xts-offset.bin")
        try Data([UInt8](repeating: 0xAA, count: Int(sectionStart)) + ciphertext).write(to: url)
        let reader = try FileRangeReader(url: url)
        defer { reader.close() }
        let section = try SectionReader(
            reader: reader, sectionOffset: sectionStart, sectionLength: UInt64(ciphertext.count),
            key: key, ctrValue: 0, encryptionType: 2, ncaBaseOffset: 0
        )

        XCTAssertEqual(try section.read(offset: 0, length: 0x200), Array(plain[0..<0x200]))
        XCTAssertEqual(try section.read(offset: 0x1F0, length: 0x30), Array(plain[0x1F0..<0x220]))

        // What a reader that used the file offset would have returned instead.
        let wrong = try AESXTS.decrypt(
            ciphertext, key: key, startSector: sectionStart / UInt64(AESXTS.dataUnitSize)
        )
        XCTAssertNotEqual(
            try section.read(offset: 0, length: 0x200), Array(wrong[0..<0x200]),
            "the reader must not have used the section's file offset as the sector number"
        )
    }

    /// A CTR section's counter low half is the block's offset **within the NCA**, not
    /// its offset in the section and not its offset in the file the NCA is stored in.
    /// Here the NCA begins at 0x100 and the section at 0x300 in the file, so the
    /// section is 0x200 into the NCA, and a reader that used 0x300 (or 0) would
    /// produce plausible nonsense. `CTRCounterTests` covers the wider matrix.
    func testSectionReaderDecryptsCTRWithAnNCARelativeCounter() throws {
        let key = Array(0..<16).map { UInt8(0x50 &+ $0) }
        let ctrValue: UInt64 = 0x1122_3344_5566_7788
        let ncaBase: UInt64 = 0x100
        let sectionStart: UInt64 = 0x300
        let plain = (0..<0x100).map { UInt8($0 & 0xFF) }

        // Encrypt block by block, each with the counter for its own position in the
        // NCA, the way hactool's `nca_update_ctr` builds it.
        var ciphertext: [UInt8] = []
        var done = 0
        while done < plain.count {
            let count = min(16, plain.count - done)
            let counter = SectionReader.ctrCounter(
                value: ctrValue, offsetInNCA: (sectionStart - ncaBase) + UInt64(done)
            )
            ciphertext.append(contentsOf: try AESCTR.decrypt(
                Array(plain[done..<(done + count)]), key: key, counter: counter
            ))
            done += count
        }

        let url = directory.appendingPathComponent("ctr.bin")
        try Data([UInt8](repeating: 0xAA, count: Int(sectionStart)) + ciphertext).write(to: url)
        let reader = try FileRangeReader(url: url)
        defer { reader.close() }
        let section = try SectionReader(
            reader: reader, sectionOffset: sectionStart, sectionLength: UInt64(ciphertext.count),
            key: key, ctrValue: ctrValue, encryptionType: 3, ncaBaseOffset: ncaBase
        )

        for start in [0, 1, 15, 16, 17, 0x40, 0x80] {
            let want = min(17, plain.count - start)
            XCTAssertEqual(
                try section.read(offset: UInt64(start), length: want),
                Array(plain[start..<(start + want)]),
                "offset \(start)"
            )
        }
    }

    func testSectionReaderRefusesAReadPastTheEnd() throws {
        let key = [UInt8](repeating: 0x11, count: 32)
        let plain = [UInt8](repeating: 0, count: 0x400)
        let ciphertext = try encrypted(plain, key: key)
        let url = directory.appendingPathComponent("bounds.bin")
        try Data(ciphertext).write(to: url)
        let reader = try FileRangeReader(url: url)
        defer { reader.close() }
        let section = try SectionReader(
            reader: reader, sectionOffset: 0, sectionLength: UInt64(ciphertext.count),
            key: key, ctrValue: 0, encryptionType: 2, ncaBaseOffset: 0
        )

        XCTAssertThrowsError(try section.read(offset: 0x3F0, length: 0x20))
    }

    func testUnsupportedEncryptionIsRefusedByName() throws {
        let url = directory.appendingPathComponent("empty.bin")
        try Data([UInt8](repeating: 0, count: 0x400)).write(to: url)
        let reader = try FileRangeReader(url: url)
        defer { reader.close() }

        // Type 4 is AES-CTR-EX, the patched update format.
        XCTAssertThrowsError(try SectionReader(
            reader: reader, sectionOffset: 0, sectionLength: 0x400,
            key: [UInt8](repeating: 0, count: 16), ctrValue: 0, encryptionType: 4, ncaBaseOffset: 0
        )) { error in
            guard case SectionReader.Error.unsupportedEncryption(let type) = error else {
                return XCTFail("expected unsupportedEncryption, got \(error)")
            }
            XCTAssertEqual(type, 4)
        }
    }

    /// The CTR counter's low half is the block's offset in the NCA, so a section at a
    /// different place in its NCA must use a different counter.
    func testCTRCounterFollowsTheOffsetInTheNCA() {
        let a = SectionReader.ctrCounter(value: 0x0102_0304_0506_0708, offsetInNCA: 0x0)
        let b = SectionReader.ctrCounter(value: 0x0102_0304_0506_0708, offsetInNCA: 0x1000)
        XCTAssertNotEqual(a, b)
        XCTAssertEqual(Array(a[0..<8]), [1, 2, 3, 4, 5, 6, 7, 8])
        // 0x1000 / 16 = 0x100, which is the last byte of the counter's low half.
        XCTAssertEqual(b[15], 0x00)
        XCTAssertEqual(b[14], 0x01)
    }
}
