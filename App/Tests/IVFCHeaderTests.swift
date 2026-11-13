import XCTest

/// The IVFC header, checked against the documented byte layout rather than against
/// the parser's own idea of it.
///
/// The bug these exist for: a real RomFS header says **7** at +0x0C and this reader
/// required **6**, so it rejected every real game's RomFS at the first byte
/// (The King is Watching, on a device). The synthetic fixture had written 6 too, so
/// every test agreed with the bug. Here the header is assembled by hand from the
/// offsets in the references, with literals and no constants from the parser:
///
/// - hactool `ivfc.h`, `ivfc_hdr_t`: magic, id, master_hash_size, num_levels,
///   `level_headers[IVFC_MAX_LEVEL = 6]` (0x18 each), `_0xA0[0x20]`, `master_hash[0x20]`.
/// - switchbrew NCA, `IntegrityMetaInfo`: Magic 0x0, Version 0x4, MasterHashSize 0x8,
///   InfoLevelHash 0xC (0xB4 bytes: `MaxLayers` 0x0, `Levels` 0x4 for 0x90 bytes,
///   `SignatureSalt` 0x94), MasterHash 0xC0.
/// - hacPack `nca.c`: writes `num_levels = 0x7` while filling `level_headers[0...5]`
///   with `block_size = 0x0E`.
final class IVFCHeaderTests: XCTestCase {

    private var directory: URL!

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("SwitchForgeIVFC-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    // MARK: - Building a header by hand

    private func le32(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: v >> (8 * UInt32($0))) } }
    private func le64(_ v: UInt64) -> [UInt8] { (0..<8).map { UInt8(truncatingIfNeeded: v >> (8 * UInt64($0))) } }

    private func put(_ h: inout [UInt8], _ at: Int, _ bytes: [UInt8]) {
        h.replaceSubrange(at..<(at + bytes.count), with: bytes)
    }

    private struct Record {
        var offset: UInt64
        var size: UInt64
        var log2: UInt32
    }

    /// A hacPack-shaped set of records: 0x4000 blocks (log2 0x0E), each level
    /// following the one before it.
    private let records: [Record] = [
        Record(offset: 0x0000, size: 0x20, log2: 0x0E),
        Record(offset: 0x0020, size: 0x20, log2: 0x0E),
        Record(offset: 0x0040, size: 0x20, log2: 0x0E),
        Record(offset: 0x0060, size: 0x40, log2: 0x0E),
        Record(offset: 0x00A0, size: 0x80, log2: 0x0E),
        Record(offset: 0x4000, size: 0x9000, log2: 0x0E)
    ]

    private func header(
        magic: [UInt8] = Array("IVFC".utf8),
        id: UInt32 = 0x0002_0000,
        masterHashSize: UInt32 = 0x20,
        layers: UInt32 = 7,
        records custom: [Record]? = nil,
        length: Int = 0xE0
    ) -> [UInt8] {
        var h = [UInt8](repeating: 0, count: 0xE0)
        put(&h, 0x00, magic)
        put(&h, 0x04, le32(id))
        put(&h, 0x08, le32(masterHashSize))
        put(&h, 0x0C, le32(layers))
        for (i, r) in (custom ?? records).enumerated() {
            let base = 0x10 + i * 0x18          // Levels start at 0x10, 0x18 bytes each
            put(&h, base, le64(r.offset))
            put(&h, base + 0x08, le64(r.size))
            put(&h, base + 0x10, le32(r.log2))
            // base + 0x14: reserved, left zero
        }
        put(&h, 0xA0, [UInt8](repeating: 0xEE, count: 0x20))                      // SignatureSalt
        put(&h, 0xC0, (0..<0x20).map { UInt8(0x30 + $0) })                        // MasterHash
        return Array(h.prefix(length))
    }

    // MARK: - The observed header

    /// The value a real device reported: 7 layers. It must parse, with six records.
    func testTheObservedLayerCountOfSevenParses() throws {
        let ivfc = try IVFC.parse(header(layers: 7))
        XCTAssertEqual(ivfc.layerCount, 7)
        XCTAssertEqual(ivfc.levels.count, 6, "seven layers, but only six level records")
        XCTAssertEqual(ivfc.id, 0x20000)
    }

    func testAllSixLevelRecordsAreReadFromTheirOwnOffsets() throws {
        let ivfc = try IVFC.parse(header())
        for (i, expected) in records.enumerated() {
            XCTAssertEqual(ivfc.levels[i].logicalOffset, expected.offset, "level \(i) offset")
            XCTAssertEqual(ivfc.levels[i].hashDataSize, expected.size, "level \(i) size")
            XCTAssertEqual(ivfc.levels[i].blockSizeLog2, expected.log2, "level \(i) block size field")
            XCTAssertEqual(ivfc.levels[i].blockSize, 0x4000, "level \(i) block size in bytes")
        }
    }

    /// 0xA0..0xC0 is the salt (hactool: reserved). A seventh record would start
    /// there, so the salt must never leak into a record or into the master hash.
    func testTheSaltIsNotARecordAndTheMasterHashIsAt0xC0() throws {
        let ivfc = try IVFC.parse(header())
        XCTAssertEqual(ivfc.masterHash, (0..<0x20).map { UInt8(0x30 + $0) })
        XCTAssertEqual(ivfc.masterHash.count, 0x20)
        XCTAssertFalse(ivfc.masterHash.contains(0xEE), "the salt was read as the master hash")
        XCTAssertEqual(ivfc.levels.last?.logicalOffset, 0x4000, "the last record is level 5, not salt bytes")
    }

    func testTheRomFSIsTheLastRecordAsHactoolHasIt() throws {
        let ivfc = try IVFC.parse(header())
        // hactool: romfs_offset = ivfc_levels[IVFC_MAX_LEVEL - 1].data_offset, i.e. [5].
        XCTAssertEqual(IVFC.dataLevelIndex, 5)
        XCTAssertEqual(ivfc.romfsOffset, 0x4000)
        XCTAssertEqual(ivfc.levels[IVFC.dataLevelIndex].hashDataSize, 0x9000)
    }

    /// The same bytes at their place in an FS header (+0x8), which is where a real
    /// section carries them.
    func testTheHeaderIsFoundAtFSHeaderOffset8() throws {
        var fs = [UInt8](repeating: 0x77, count: 0x200)
        put(&fs, 0x8, header())
        let ivfc = try IVFC.parse(fsHeader: fs)
        XCTAssertEqual(ivfc.layerCount, 7)
        XCTAssertEqual(ivfc.levels[5].logicalOffset, 0x4000)
        XCTAssertEqual(ivfc.masterHash, (0..<0x20).map { UInt8(0x30 + $0) })
    }

    // MARK: - What is refused

    func testTheWrongMagicIsRefused() {
        for magic in [Array("IVFD".utf8), Array("ivfc".utf8), [0, 0, 0, 0], Array("PFS0".utf8)] as [[UInt8]] {
            XCTAssertThrowsError(try IVFC.parse(header(magic: magic))) { error in
                guard case IVFC.Error.notIVFC = error else {
                    return XCTFail("expected notIVFC for \(magic), got \(error)")
                }
            }
        }
    }

    func testAMasterHashSizeOtherThan0x20IsRefused() {
        for size: UInt32 in [0, 0x10, 0x1F, 0x21, 0x40, 0xFFFF_FFFF] {
            XCTAssertThrowsError(try IVFC.parse(header(masterHashSize: size))) { error in
                guard case IVFC.Error.badMasterHashSize(let found) = error else {
                    return XCTFail("expected badMasterHashSize for 0x\(String(size, radix: 16)), got \(error)")
                }
                XCTAssertEqual(found, size)
            }
        }
    }

    /// Only 7 is accepted. 6 is refused too: it was the old, wrong expectation and
    /// nothing in the references gives an NCA RomFS that value.
    func testEveryLayerCountOtherThanSevenIsRefused() {
        for layers: UInt32 in [0, 1, 2, 5, 6, 8, 9, 0x100, 0xFFFF_FFFF] {
            XCTAssertThrowsError(try IVFC.parse(header(layers: layers)), "layers \(layers)") { error in
                guard case IVFC.Error.unsupportedLayerCount(let found) = error else {
                    return XCTFail("expected unsupportedLayerCount for \(layers), got \(error)")
                }
                XCTAssertEqual(found, layers)
            }
        }
    }

    func testTheRefusalSaysWhatTheFieldCounts() {
        XCTAssertThrowsError(try IVFC.parse(header(layers: 6))) { error in
            let text = error.localizedDescription
            XCTAssertTrue(text.contains("layer"), text)
            XCTAssertTrue(text.contains("7"), text)
            XCTAssertTrue(text.contains("master"), text)
        }
    }

    func testATruncatedHeaderIsRefused() {
        for length in [0, 1, 4, 0x10, 0xC0, 0xDF] {
            XCTAssertThrowsError(try IVFC.parse(header(length: length)), "length \(length)") { error in
                guard case IVFC.Error.tooShort = error else {
                    return XCTFail("expected tooShort for \(length), got \(error)")
                }
            }
        }
        // Inside an FS header, one byte short of fitting at +0x8.
        XCTAssertThrowsError(try IVFC.parse(fsHeader: [UInt8](repeating: 0, count: 0xE7))) { error in
            guard case IVFC.Error.tooShort = error else {
                return XCTFail("expected tooShort, got \(error)")
            }
        }
    }

    func testTheBlockSizeFieldIsAShiftAndOutOfRangeShiftsDescribeNoBlock() throws {
        func blockSize(_ log2: UInt32) throws -> UInt64 {
            var r = records
            r[0].log2 = log2
            return try IVFC.parse(header(records: r)).levels[0].blockSize
        }
        XCTAssertEqual(try blockSize(0x0E), 0x4000)
        XCTAssertEqual(try blockSize(9), 0x200)
        XCTAssertEqual(try blockSize(5), 0x20)
        XCTAssertEqual(try blockSize(30), 1 << 30)
        // Not a usable block: below SHA-256's digest size, or a shift that would
        // overflow or ask for gigabytes.
        for log2: UInt32 in [0, 1, 4, 31, 32, 63, 64, 0xFFFF_FFFF] {
            XCTAssertEqual(try blockSize(log2), 0, "shift \(log2)")
        }
    }

    // MARK: - Verification against hand-built geometry

    /// A real, valid section from the fixture, with its header bytes then edited to
    /// break one property at a time. The fixture's hashes are SHA-256 from CryptoKit
    /// and its header says 7, so nothing here depends on the parser's own output.
    private func section(for built: SyntheticRomFS.Built) throws -> (FileRangeReader, SectionReader) {
        let url = directory.appendingPathComponent("section-\(UUID().uuidString).bin")
        try Data(built.section).write(to: url)
        let reader = try FileRangeReader(url: url)
        let sr = try SectionReader(
            reader: reader, sectionOffset: 0, sectionLength: UInt64(built.section.count),
            key: [], ctrValue: 0, encryptionType: 1, ncaBaseOffset: 0
        )
        return (reader, sr)
    }

    private func bigImage() -> SyntheticRomFS.Built {
        // Large enough that every level has more than one block with 0x200 blocks.
        SyntheticRomFS.build(files: [
            ("a.bin", (0..<5000).map { UInt8(truncatingIfNeeded: $0 &* 13) }),
            ("dir/b.bin", (0..<3000).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ 1) })
        ])
    }

    func testAValidSevenLayerHeaderVerifiesEverySixLevel() throws {
        let built = bigImage()
        XCTAssertEqual(
            Array(built.ivfcHeader[0x0C..<0x10]), [7, 0, 0, 0],
            "the fixture must carry the observed value"
        )
        let (reader, sr) = try section(for: built)
        defer { reader.close() }

        let ivfc = try IVFC.parse(built.ivfcHeader)
        let reports = try IVFC.verify(section: sr, header: ivfc)
        XCTAssertEqual(reports.count, 6)
        XCTAssertEqual(reports.map { $0.index }, [0, 1, 2, 3, 4, 5])
        XCTAssertGreaterThan(reports.reduce(0) { $0 + $1.blocks }, 6, "every level should have been walked")
    }

    func testACorruptedMasterHashIsCaughtByLevelZero() throws {
        let built = bigImage()
        let (reader, sr) = try section(for: built)
        defer { reader.close() }

        var header = built.ivfcHeader
        header[0xC0] ^= 0x01
        let ivfc = try IVFC.parse(header)
        XCTAssertThrowsError(try IVFC.verify(section: sr, header: ivfc, through: 1)) { error in
            guard case IVFC.Error.masterHashMismatch = error else {
                return XCTFail("expected masterHashMismatch, got \(error)")
            }
        }
    }

    func testACorruptedIntermediateLevelIsNamed() throws {
        let built = bigImage()
        let ivfc = try IVFC.parse(built.ivfcHeader)
        for level in [1, 2, 3, 4] {
            var copy = built
            copy.section[Int(ivfc.levels[level].logicalOffset) + 3] ^= 0x40
            let (reader, sr) = try section(for: copy)
            defer { reader.close() }
            XCTAssertThrowsError(try IVFC.verify(section: sr, header: ivfc), "level \(level)") { error in
                guard case IVFC.Error.levelMismatch(let found, _, _, _) = error else {
                    return XCTFail("expected levelMismatch, got \(error)")
                }
                XCTAssertEqual(found, level)
            }
        }
    }

    func testACorruptedFinalRomFSBlockIsCaughtAtTheDataLevelAfterEveryLevelAbovePassed() throws {
        var built = bigImage()
        let ivfc = try IVFC.parse(built.ivfcHeader)
        let last = ivfc.levels[5]
        // A byte in the middle of the final block, inside the RomFS data itself.
        built.section[Int(last.logicalOffset + last.hashDataSize) - 5] ^= 0x80

        let (reader, sr) = try section(for: built)
        defer { reader.close() }

        // Everything down to level 4 still verifies: the damage is below the hashes.
        XCTAssertNoThrow(try IVFC.verify(section: sr, header: ivfc, through: 5))
        XCTAssertThrowsError(try IVFC.verify(section: sr, header: ivfc)) { error in
            guard case IVFC.Error.levelMismatch(let level, _, _, _) = error else {
                return XCTFail("expected levelMismatch, got \(error)")
            }
            XCTAssertEqual(level, 5)
        }
    }

    func testInvalidLevelGeometryIsRefusedBeforeAnythingIsHashed() throws {
        let built = bigImage()
        let (reader, sr) = try section(for: built)
        defer { reader.close() }
        let length = UInt64(built.section.count)

        func mutated(level: Int, offset: UInt64? = nil, size: UInt64? = nil, log2: UInt32? = nil) throws -> IVFC {
            var h = built.ivfcHeader
            let base = 0x10 + level * 0x18
            if let offset { put(&h, base, le64(offset)) }
            if let size { put(&h, base + 8, le64(size)) }
            if let log2 { put(&h, base + 0x10, le32(log2)) }
            return try IVFC.parse(h)
        }

        // A level whose data starts past the end of the section.
        XCTAssertThrowsError(try IVFC.verify(section: sr, header: try mutated(level: 2, offset: length + 1))) {
            guard case IVFC.Error.badLevel(let index, _) = $0 else { return XCTFail("got \($0)") }
            XCTAssertEqual(index, 2)
        }
        // A level that begins inside the section and runs off the end of it.
        XCTAssertThrowsError(try IVFC.verify(section: sr, header: try mutated(level: 1, size: length))) {
            guard case IVFC.Error.badLevel(let index, _) = $0 else { return XCTFail("got \($0)") }
            XCTAssertEqual(index, 1)
        }
        // Geometry whose sum wraps a 64-bit integer must not wrap into range.
        XCTAssertThrowsError(try IVFC.verify(section: sr, header: try mutated(level: 2, offset: UInt64.max - 4))) {
            guard case IVFC.Error.badLevel = $0 else { return XCTFail("got \($0)") }
        }
        XCTAssertThrowsError(try IVFC.verify(section: sr, header: try mutated(level: 3, size: UInt64.max))) {
            guard case IVFC.Error.badLevel = $0 else { return XCTFail("got \($0)") }
        }
        // A level that describes no data.
        XCTAssertThrowsError(try IVFC.verify(section: sr, header: try mutated(level: 0, size: 0))) {
            guard case IVFC.Error.badLevel(let index, _) = $0 else { return XCTFail("got \($0)") }
            XCTAssertEqual(index, 0)
        }
        // A RomFS that starts outside the section.
        XCTAssertThrowsError(try IVFC.verify(section: sr, header: try mutated(level: 5, offset: length))) {
            guard case IVFC.Error.romfsOffsetOutsideSection = $0 else { return XCTFail("got \($0)") }
        }
        // Block-size shifts that cannot describe a block (4 and 21 are valid shifts of
        // bytes the verifier will not accept: smaller than a digest, larger than 1 MiB).
        for log2: UInt32 in [0, 4, 21, 31, 40, 0xFFFF_FFFF] {
            XCTAssertThrowsError(try IVFC.verify(section: sr, header: try mutated(level: 0, log2: log2)), "shift \(log2)") {
                guard case IVFC.Error.badLevel(let index, _) = $0 else { return XCTFail("got \($0)") }
                XCTAssertEqual(index, 0)
            }
        }
    }
}
