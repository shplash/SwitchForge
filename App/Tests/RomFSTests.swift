import XCTest
import CryptoKit
import Foundation

/// Tests for the RomFS path: IVFC parsing and verification, the RomFS filesystem
/// walk, the streaming section reader, and the whole extraction.
///
/// The fixture (`SyntheticRomFS`) builds a real IVFC chain and a real RomFS
/// metadata tree, so a pass means the reader reproduced content it did not
/// describe. It is still synthetic content: no game dump has been read here.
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
            encryptionType: encryptionType
        )
        return (reader, section)
    }

    /// Encrypts the fixture's section the way an NCA stores it.
    private func encrypted(_ plain: [UInt8], key: [UInt8]) throws -> [UInt8] {
        try AESXTS.encrypt(plain, key: key, startSector: 0)
    }

    // MARK: - The IVFC header

    func testIVFCHeaderParsesFromTheFSHeaderAtItsRealOffset() throws {
        let built = SyntheticRomFS.build()
        var fsHeader = [UInt8](repeating: 0xEE, count: 0x200)
        SyntheticPackage.put(&fsHeader, 0x8, built.ivfcHeader)

        let ivfc = try IVFC.parse(fsHeader: fsHeader)
        XCTAssertEqual(ivfc.masterHash.count, 0x20)
        XCTAssertEqual(ivfc.numLevels, UInt32(IVFC.maxLevels))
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
        XCTAssertEqual(reports.last?.dataSize, UInt64(SyntheticRomFS.romfsImage(files: built.files).count))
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
            key: [UInt8](repeating: 0x22, count: 32), ctrValue: 0, encryptionType: 2
        )
        let ivfc = try IVFC.parse(built.ivfcHeader)
        XCTAssertThrowsError(try IVFC.verify(section: wrong, header: ivfc, through: 1))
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

    /// A file whose offset and size lie past the image is reported, not read.
    func testAFileOutsideTheImageIsRefused() throws {
        let built = SyntheticRomFS.build()
        var image = SyntheticRomFS.romfsImage(files: built.files)
        // The first file entry's size field: header 0x50, one hash table 0x20, then
        // the directory metadata; find the file table from the header instead.
        let fileMetaOffset = Int(PFS0.readU64(image, 0x38))
        SyntheticPackage.put(&image, fileMetaOffset + 0x10, SyntheticPackage.u64(0xFFFF_FFFF))

        var section = [UInt8](repeating: 0, count: Int(built.romfsOffset) + image.count)
        section.replaceSubrange(Int(built.romfsOffset)..<section.count, with: image)

        let url = directory.appendingPathComponent("badromfs.bin")
        try Data(section).write(to: url)
        let reader = try FileRangeReader(url: url)
        defer { reader.close() }
        let sr = try SectionReader(
            reader: reader, sectionOffset: 0, sectionLength: UInt64(section.count),
            key: [], ctrValue: 0, encryptionType: 1
        )

        XCTAssertThrowsError(try RomFS.entries(
            section: sr, romfsOffset: built.romfsOffset, imageLength: UInt64(image.count)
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

        var section = [UInt8](repeating: 0, count: Int(built.romfsOffset) + image.count)
        section.replaceSubrange(Int(built.romfsOffset)..<section.count, with: image)

        let url = directory.appendingPathComponent("traverse.bin")
        try Data(section).write(to: url)
        let reader = try FileRangeReader(url: url)
        defer { reader.close() }
        let sr = try SectionReader(
            reader: reader, sectionOffset: 0, sectionLength: UInt64(section.count),
            key: [], ctrValue: 0, encryptionType: 1
        )

        XCTAssertThrowsError(try RomFS.entries(
            section: sr, romfsOffset: built.romfsOffset, imageLength: UInt64(image.count)
        )) { error in
            guard case RomFS.Error.badName = error else {
                return XCTFail("expected badName, got \(error)")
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
            key: key, ctrValue: 0, encryptionType: 2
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
            key: key, ctrValue: 0, encryptionType: 2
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
            key: [UInt8](repeating: 0, count: 16), ctrValue: 0, encryptionType: 4
        )) { error in
            guard case SectionReader.Error.unsupportedEncryption(let type) = error else {
                return XCTFail("expected unsupportedEncryption, got \(error)")
            }
            XCTAssertEqual(type, 4)
        }
    }

    /// The CTR counter's low half is the block's absolute offset in the file, so a
    /// section read from a different place in the file must use a different counter.
    func testCTRCounterFollowsTheAbsoluteOffset() {
        let a = SectionReader.ctrCounter(value: 0x0102_0304_0506_0708, absoluteOffset: 0x0)
        let b = SectionReader.ctrCounter(value: 0x0102_0304_0506_0708, absoluteOffset: 0x1000)
        XCTAssertNotEqual(a, b)
        XCTAssertEqual(Array(a[0..<8]), [1, 2, 3, 4, 5, 6, 7, 8])
        // 0x1000 / 16 = 0x100, which is the last byte of the counter's low half.
        XCTAssertEqual(b[15], 0x00)
        XCTAssertEqual(b[14], 0x01)
    }
}
