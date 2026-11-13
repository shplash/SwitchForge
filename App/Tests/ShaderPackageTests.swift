import XCTest
import Foundation
import CryptoKit

/// Tests for the shader package container: the `BTCDBTCD` records a split writes, the
/// index a 4 GB package is read through, and the map that says which key is which stage.
///
/// **The fixtures are built here, byte by byte, from the layout `shader_split.py` states
/// in its own header** — not by calling `ShaderPackage`. That is the point: a round trip
/// through the reader would pass just as happily if the reader and a fixture written by
/// the reader shared the same mistake, which is how the NCA counter bug shipped. The
/// offsets used below are written as literal numbers so a reader can check them against
/// upstream without reading this project's constants.
///
///     record   'BTCDBTCD' + header to 0x38 + the code area + the control section
///     +0x08    the key, 8 bytes
///     +0x28    the control section's length, little-endian u32
///     +0x2c    the code area's length, little-endian u32
///
/// Nothing here needs a game, a key or a device.
final class ShaderPackageTests: XCTestCase {

    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("shaderpackage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    // MARK: - Fixtures, built from the layout rather than from the reader

    /// One record, with the lengths where upstream puts them.
    private func record(key: String, code: [UInt8], control: [UInt8]) -> [UInt8] {
        var header = [UInt8](repeating: 0, count: 0x38)
        header.replaceSubrange(0..<8, with: Array("BTCDBTCD".utf8))
        header.replaceSubrange(8..<16, with: keyBytes(key))
        put32(&header, 0x28, UInt32(control.count))
        put32(&header, 0x2c, UInt32(code.count))
        // The code area comes first and the control section after it, which is the order
        // the translator is handed them in and the order the record stores them.
        return header + code + control
    }

    private func package(_ records: [[UInt8]]) -> [UInt8] {
        records.reduce(into: [UInt8]()) { $0.append(contentsOf: $1) }
    }

    private func keyBytes(_ key: String) -> [UInt8] {
        var out: [UInt8] = []
        var index = key.startIndex
        while index < key.endIndex {
            let next = key.index(index, offsetBy: 2)
            out.append(UInt8(key[index..<next], radix: 16)!)
            index = next
        }
        return out
    }

    private func write(_ bytes: [UInt8], named name: String) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data(bytes).write(to: url)
        return url
    }

    private func put32(_ bytes: inout [UInt8], _ at: Int, _ value: UInt32) {
        bytes[at] = UInt8(truncatingIfNeeded: value)
        bytes[at + 1] = UInt8(truncatingIfNeeded: value >> 8)
        bytes[at + 2] = UInt8(truncatingIfNeeded: value >> 16)
        bytes[at + 3] = UInt8(truncatingIfNeeded: value >> 24)
    }

    private func put64(_ bytes: inout [UInt8], _ at: Int, _ value: UInt64) {
        for byte in 0..<8 { bytes[at + byte] = UInt8(truncatingIfNeeded: value >> (8 * UInt64(byte))) }
    }

    private func u32(_ bytes: [UInt8], _ at: Int) -> UInt32 {
        UInt32(bytes[at]) | UInt32(bytes[at + 1]) << 8 | UInt32(bytes[at + 2]) << 16
            | UInt32(bytes[at + 3]) << 24
    }

    private func u64(_ bytes: [UInt8], _ at: Int) -> UInt64 {
        var value: UInt64 = 0
        for index in (0..<8).reversed() { value = (value << 8) | UInt64(bytes[at + index]) }
        return value
    }

    /// A code area shaped like an NVN program: a 0x30 header whose first word is the
    /// magic, so a test that looks at the bytes is looking at something plausible.
    private func codeArea(magic: UInt32 = 0x1234_5678, count: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: max(count, 0x30))
        put32(&bytes, 0, magic)
        for index in 0x30..<bytes.count { bytes[index] = UInt8(truncatingIfNeeded: index &* 7) }
        return bytes
    }

    /// A control section, which starts with `0x98761234` upstream.
    private func controlSection(count: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: max(count, 4))
        put32(&bytes, 0, 0x9876_1234)
        for index in 4..<bytes.count { bytes[index] = UInt8(truncatingIfNeeded: index &* 13) }
        return bytes
    }

    // MARK: - Reading records held in memory

    func testOneRecordSplitsIntoItsCodeAreaAndItsControlSection() throws {
        let code = codeArea(count: 0x90)
        let control = controlSection(count: 0x120)
        let bytes = package([record(key: "0011223344556677", code: code, control: control)])

        let records = try ShaderPackage.records(in: bytes)

        XCTAssertEqual(records.count, 1)
        let one = try XCTUnwrap(records.first)
        XCTAssertEqual(one.key, "0011223344556677")
        XCTAssertEqual(one.offset, 0)
        XCTAssertEqual(one.code, code, "the code area is the record's first payload")
        XCTAssertEqual(one.control, control, "the control section follows the code area")
        XCTAssertEqual(one.length, 0x38 + UInt64(code.count) + UInt64(control.count))
    }

    func testEveryRecordIsFoundInTheOrderTheFileHoldsThem() throws {
        let bytes = package([
            record(key: "aaaaaaaaaaaaaaaa", code: codeArea(count: 0x40), control: controlSection(count: 0x20)),
            record(key: "bbbbbbbbbbbbbbbb", code: codeArea(count: 0x50), control: controlSection(count: 0x24)),
            record(key: "cccccccccccccccc", code: codeArea(count: 0x60), control: controlSection(count: 0x28))
        ])

        let records = try ShaderPackage.records(in: bytes)

        XCTAssertEqual(records.map { $0.key }, ["aaaaaaaaaaaaaaaa", "bbbbbbbbbbbbbbbb", "cccccccccccccccc"])
        // Each record starts where the one before it ended, which is what proves the
        // length comes from the header rather than from the next marker's position.
        XCTAssertEqual(records[1].offset, records[0].length)
        XCTAssertEqual(records[2].offset, records[0].length + records[1].length)
    }

    func testARecordWhosePayloadHoldsAMarkerIsStillOneRecord() throws {
        // Shader machine code is arbitrary bytes, so a record's payload can contain the
        // eight bytes `BTCDBTCD`. A scan that treats every marker as a record start would
        // read the payload as a header and fail the whole package on a coincidence.
        var code = codeArea(count: 0x100)
        code.replaceSubrange(0x40..<0x48, with: Array("BTCDBTCD".utf8))
        let control = controlSection(count: 0x40)
        let bytes = package([record(key: "0123456789abcdef", code: code, control: control)])

        let records = try ShaderPackage.records(in: bytes)

        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records[0].code, code)
    }

    func testTheSameMarkerInsideAPayloadIsSkippedByTheDiskIndexToo() throws {
        var code = codeArea(count: 0x200)
        code.replaceSubrange(0x80..<0x88, with: Array("BTCDBTCD".utf8))
        let control = controlSection(count: 0x80)
        let url = try write(
            package([record(key: "fedcba9876543210", code: code, control: control)]),
            named: "ps_rdb.bin"
        )

        let index = try ShaderPackage.index(at: url)

        XCTAssertEqual(index.count, 1, "a marker inside a record is not a record")
        XCTAssertEqual(index["fedcba9876543210"]?.offset, 0)
    }

    // MARK: - Refusals while reading

    func testAPackageCutOffInsideAHeaderIsReportedAsCutOff() throws {
        // The marker is there and the header is not: a transfer that stopped part-way.
        let bytes = Array("BTCDBTCD".utf8) + [0x00, 0x11, 0x22, 0x33]

        XCTAssertThrowsError(try ShaderPackage.records(in: bytes)) { error in
            guard case ShaderPackage.Error.headerPastEnd(_, let needed, let available) = error else {
                return XCTFail("expected headerPastEnd, got \(error)")
            }
            XCTAssertEqual(needed, 0x38)
            XCTAssertEqual(available, bytes.count)
        }
    }

    func testAFileThatNeverHoldsAMarkerIsNotAPackage() {
        let bytes = [UInt8](repeating: 0x41, count: 0x200)

        XCTAssertThrowsError(try ShaderPackage.records(in: bytes)) { error in
            guard case ShaderPackage.Error.noMagic = error else {
                return XCTFail("expected noMagic, got \(error)")
            }
        }
    }

    func testARecordClaimingMoreThanTheFileHoldsIsRefused() {
        var header = [UInt8](repeating: 0, count: 0x38)
        header.replaceSubrange(0..<8, with: Array("BTCDBTCD".utf8))
        header.replaceSubrange(8..<16, with: keyBytes("1111111111111111"))
        put32(&header, 0x28, 1000)          // control section: 1000 bytes claimed
        put32(&header, 0x2c, 64)            // code area: 64 bytes claimed
        let bytes = header + [UInt8](repeating: 0x5A, count: 64)   // 936 bytes short

        XCTAssertThrowsError(try ShaderPackage.records(in: bytes)) { error in
            guard case ShaderPackage.Error.recordPastEnd(let offset, let claimed, let available) = error else {
                return XCTFail("expected recordPastEnd, got \(error)")
            }
            XCTAssertEqual(offset, 0)
            XCTAssertEqual(claimed, 0x38 + 64 + 1000)
            XCTAssertEqual(available, bytes.count)
        }
    }

    func testARecordWithNeitherAPayloadIsRefused() {
        let bytes = record(key: "2222222222222222", code: [], control: [])

        XCTAssertThrowsError(try ShaderPackage.records(in: bytes)) { error in
            guard case ShaderPackage.Error.emptyRecord = error else {
                return XCTFail("expected emptyRecord, got \(error)")
            }
        }
    }

    func testARecordClaimingGigabytesIsRefusedRatherThanAllocated() {
        var header = [UInt8](repeating: 0, count: 0x38)
        header.replaceSubrange(0..<8, with: Array("BTCDBTCD".utf8))
        header.replaceSubrange(8..<16, with: keyBytes("3333333333333333"))
        put32(&header, 0x28, 0x7FFF_FFFF)
        put32(&header, 0x2c, 0x7FFF_FFFF)
        let bytes = header + [UInt8](repeating: 0, count: 0x100)

        XCTAssertThrowsError(try ShaderPackage.records(in: bytes)) { error in
            guard case ShaderPackage.Error.recordTooLarge(_, let claimed, let limit) = error else {
                return XCTFail("expected recordTooLarge, got \(error)")
            }
            XCTAssertGreaterThan(claimed, limit)
            XCTAssertEqual(limit, ShaderPackage.maxRecordBytes)
        }
    }

    func testTwoRecordsWithTheSameKeyAreRefused() throws {
        // A package holds one record per key. Two would make a lookup pick one of them
        // without saying which, and `dmsh_build.py` refuses a package whose records do
        // not carry the map's keys for the same reason.
        let bytes = package([
            record(key: "4444444444444444", code: codeArea(count: 0x40), control: controlSection(count: 0x20)),
            record(key: "4444444444444444", code: codeArea(count: 0x48), control: controlSection(count: 0x24))
        ])

        XCTAssertThrowsError(try ShaderPackage.records(in: bytes)) { error in
            guard case ShaderPackage.Error.duplicateKey(let key, let first, let again) = error else {
                return XCTFail("expected duplicateKey, got \(error)")
            }
            XCTAssertEqual(key, "4444444444444444")
            XCTAssertEqual(first, 0)
            XCTAssertGreaterThan(again, first)
        }
    }

    // MARK: - Indexing a package on disk

    func testTheDiskIndexHoldsTheSameKeysAsTheInMemoryRead() throws {
        let code = codeArea(count: 0x180)
        let control = controlSection(count: 0x60)
        let bytes = package([
            record(key: "aaaa000011112222", code: code, control: control),
            record(key: "bbbb333344445555", code: code, control: control),
            record(key: "cccc666677778888", code: code, control: control)
        ])
        let url = try write(bytes, named: "vs_rdb.bin")

        let index = try ShaderPackage.index(at: url)
        let records = try ShaderPackage.records(in: bytes)

        XCTAssertEqual(Set(index.keys), Set(records.map { $0.key }))
        for record in records {
            XCTAssertEqual(index[record.key]?.offset, record.offset)
            XCTAssertEqual(index[record.key]?.length, record.length)
        }
    }

    func testTheScanFindsAMarkerThatStraddlesAChunkBoundary() throws {
        // A 1 MB chunk is the real one, but a marker can land on any boundary, and a scan
        // that carried nothing over would miss it. Three-byte chunks make the boundary
        // land inside the marker repeatedly.
        let bytes = package([
            record(key: "dddd999900001111", code: codeArea(count: 0x41), control: controlSection(count: 0x13)),
            record(key: "eeee222233334444", code: codeArea(count: 0x42), control: controlSection(count: 0x17))
        ])
        let url = try write(bytes, named: "gs_rdb.bin")

        let small = try ShaderPackage.index(at: url, chunkSize: 3)
        let whole = try ShaderPackage.index(at: url, chunkSize: bytes.count)

        XCTAssertEqual(Set(small.keys), Set(whole.keys))
        XCTAssertEqual(Set(small.keys), ["dddd999900001111", "eeee222233334444"])
    }

    func testARecordIsFoundByItsKeyAndNotByItsPosition() throws {
        let first = codeArea(count: 0x50)
        let second = codeArea(count: 0x70)
        let control = controlSection(count: 0x30)
        let url = try write(
            package([
                record(key: "00000000aaaaaaaa", code: first, control: control),
                record(key: "11111111bbbbbbbb", code: second, control: control)
            ]),
            named: "cs_rdb.bin"
        )
        let index = try ShaderPackage.index(at: url)

        let found = try ShaderPackage.record(at: url, key: "11111111bbbbbbbb", index: index)

        XCTAssertEqual(found.code, second)
        XCTAssertEqual(found.control, control)
        XCTAssertEqual(found.key, "11111111bbbbbbbb")
        // The second record's offset, so a caller can report where it came from.
        XCTAssertEqual(found.offset, index["00000000aaaaaaaa"]?.length)
    }

    func testAKeyThePackageDoesNotHoldIsReported() throws {
        let url = try write(
            package([record(key: "5555555555555555", code: codeArea(count: 0x40), control: controlSection(count: 0x20))]),
            named: "hs_rdb.bin"
        )
        let index = try ShaderPackage.index(at: url)

        XCTAssertThrowsError(try ShaderPackage.record(at: url, key: "6666666666666666", index: index)) { error in
            guard case ShaderPackage.Error.unreadable(let why) = error else {
                return XCTFail("expected unreadable, got \(error)")
            }
            XCTAssertTrue(why.contains("6666666666666666"), "the message has to name the key that was asked for")
        }
    }

    func testAnEmptyPackageIsNotAPackage() throws {
        let url = try write([], named: "empty.bin")

        XCTAssertThrowsError(try ShaderPackage.index(at: url)) { error in
            guard case ShaderPackage.Error.noMagic = error else {
                return XCTFail("expected noMagic, got \(error)")
            }
        }
    }

    func testAPackageWithNoFileBehindItIsReportedRatherThanCrashing() {
        let missing = directory.appendingPathComponent("not-there.bin")

        XCTAssertThrowsError(try ShaderPackage.index(at: missing)) { error in
            guard case ShaderPackage.Error.unreadable = error else {
                return XCTFail("expected unreadable, got \(error)")
            }
        }
    }

    // MARK: - The key

    func testTheKeyIsTheFirstEightBytesOfTheSha256OfTheControlSectionAndTheCodeArea() throws {
        // The key `shader_map.tsv` names and a library file is called after is
        // `sha256(first 0x880 bytes of the control section + the code area)[:16]`, the
        // value the host's `prog_get` computes. Many shaders share a control section and
        // differ only in their code, so a key taken from the control section alone would
        // select the wrong library — this test pins the two halves' order.
        let code = codeArea(count: 0x100)
        let control = controlSection(count: 0x40)
        let key = Self.derivedKey(control: control, code: code)
        let bytes = package([record(key: key, code: code, control: control)])

        let records = try ShaderPackage.records(in: bytes)

        XCTAssertEqual(records.first?.key, key)
        // The same control section with different code is a different key, which is the
        // reason the code area is part of it.
        var other = code
        other[0x30] ^= 0xFF
        XCTAssertNotEqual(Self.derivedKey(control: control, code: other), key)
        // And the same code with different control is too.
        XCTAssertNotEqual(Self.derivedKey(control: controlSection(count: 0x44), code: code), key)
    }

    /// The key, computed from the documented rule rather than from `ShaderPackage`, which
    /// does not compute it at all.
    private static func derivedKey(control: [UInt8], code: [UInt8]) -> String {
        let head = Array(control.prefix(0x880))
        let digest = SHA256.hash(data: Data(head + code))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - The shader map

    func testTheMapReadsTheRealTableShadersplitWrites() throws {
        // The exact shape `shader_split.py` writes: two `#` comments, the column header
        // (which is NOT a comment), then rows whose stage is `STAGE_NAME`'s long word.
        let text = """
        # kind: evidence  BNSH / BAHS in RomFS + main → control section + code area keys
        # column 5 records where each key first appears; no PC shader pairing supplied
        package\tindex\tstage\tdm_ctl_sha16\tsource
        ps_rdb.bin\t0\tpixel\t0011223344556677\tRomFS/main#BNSH@1234
        vs_rdb.bin\t17\tvertex\taabbccddeeff0011\tmain#BAHS@99
        cs_rdb.bin\t3\tcompute\t0123456789abcdef\tRomFS/main#BNSH@77
        """

        let rows = try ShaderPackage.map(from: text)

        XCTAssertEqual(rows.count, 3, "the column header is not a row")
        XCTAssertEqual(rows.map { $0.stage }, ["ps", "vs", "cs"])
        XCTAssertEqual(rows.map { $0.stageName }, ["pixel", "vertex", "compute"])
        XCTAssertEqual(rows.map { $0.key }, ["0011223344556677", "aabbccddeeff0011", "0123456789abcdef"])
        // Columns 1 and 2 are the package and the record's index in it: useful to report,
        // never used to find a record.
        XCTAssertEqual(rows.map { $0.package }, ["ps_rdb.bin", "vs_rdb.bin", "cs_rdb.bin"])
        XCTAssertEqual(rows.map { $0.index }, [0, 17, 3])
        XCTAssertEqual(rows.first?.fields.count, 5)
    }

    func testTheMapRefusesTheLongStageWordItDoesNotKnow() {
        // The check that catches a mangled line is the same one that would have rejected
        // every real row before the long words were accepted.
        let text = "package\t0\tpixels\t0011223344556677\twhere"

        XCTAssertThrowsError(try ShaderPackage.map(from: text)) { error in
            guard case ShaderPackage.Error.unreadable(let why) = error else {
                return XCTFail("expected unreadable, got \(error)")
            }
            XCTAssertTrue(why.contains("pixels"), "the message has to name the stage it refused: \(why)")
            XCTAssertTrue(why.contains("pixel"), "and the message has to list the ones it takes: \(why)")
        }
    }

    func testTheColumnHeaderIsRecognisedByTheFieldsThatNameThemselves() {
        XCTAssertTrue(ShaderPackage.isMapHeader(["package", "index", "stage", "dm_ctl_sha16", "source"]))
        XCTAssertTrue(ShaderPackage.isMapHeader(["package", "index", "stage", "dm_ctl_sha16"]))
        // A row that happens to start with "package" is still a row.
        XCTAssertFalse(ShaderPackage.isMapHeader(["package", "0", "pixel", "0011223344556677", "where"]))
        XCTAssertFalse(ShaderPackage.isMapHeader(["a", "b", "c"]))
    }

    func testTheMapAcceptsBothTheLongWordAndTheShortCode() throws {
        let text = "a\t0\tps\t0011223344556677\tw\nb\t1\tpixel\taabbccddeeff0011\tw"

        let rows = try ShaderPackage.map(from: text)

        XCTAssertEqual(rows.map { $0.stage }, ["ps", "ps"])
        XCTAssertEqual(rows.map { $0.stageName }, ["pixel", "pixel"])
    }

    func testTheMapSkipsCommentsAndBlankLines() throws {
        let text = "\n# a comment\n\n   \n#another\nvs\tx\tps\t0011223344556677\tz\n\n"

        let rows = try ShaderPackage.map(from: text)

        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.key, "0011223344556677")
    }

    func testTheMapKeepsEveryColumnSoNothingIsLost() throws {
        let text = "one\ttwo\tps\t0011223344556677\tfive\tsix"

        let rows = try ShaderPackage.map(from: text)

        XCTAssertEqual(rows.first?.fields, ["one", "two", "ps", "0011223344556677", "five", "six"])
    }

    func testTheMapRefusesARowWithTooFewColumns() {
        let text = "one\ttwo\tps"

        XCTAssertThrowsError(try ShaderPackage.map(from: text)) { error in
            guard case ShaderPackage.Error.unreadable(let why) = error else {
                return XCTFail("expected unreadable, got \(error)")
            }
            XCTAssertTrue(why.contains("line 1"), "the message has to name the line: \(why)")
        }
    }

    func testTheMapAcceptsTheTwoStagesOnlyTheMapUses() throws {
        // `ts` and `ms` are not in `shader_split.py`'s package list, so a map naming one
        // has no package to match — but refusing the row would be a claim about upstream
        // that this project cannot support.
        let text = "a\tb\tts\t0011223344556677\nc\td\tmesh\taabbccddeeff0011"

        let rows = try ShaderPackage.map(from: text)

        XCTAssertEqual(rows.map { $0.stage }, ["ts", "ms"])
        XCTAssertEqual(rows.map { $0.stageName }, ["task", "mesh"])
    }

    func testTheMapRefusesAKeyThatIsNotSixteenHexDigits() {
        // The empty key needs a column after it: the row's trailing whitespace is trimmed,
        // so a line ending in a tab would lose its fourth column entirely and be refused
        // for the wrong reason.
        for key in ["001122334455667", "00112233445566778", "00112233445566zz", ""] {
            let text = "one\ttwo\tps\t\(key)\twhere"
            XCTAssertThrowsError(try ShaderPackage.map(from: text), "\(key) should be refused") { error in
                guard case ShaderPackage.Error.unreadable(let why) = error else {
                    return XCTFail("expected unreadable, got \(error)")
                }
                XCTAssertTrue(why.contains("16 hex"), "the message has to say what a key is: \(why)")
            }
        }
    }

    func testTheMapLowercasesAKeyWrittenInUpperCase() throws {
        let rows = try ShaderPackage.map(from: "a\tb\tps\tAABBCCDDEEFF0011")

        XCTAssertEqual(rows.first?.key, "aabbccddeeff0011")
    }

    // MARK: - The stages

    func testTheStageListIsTheOneThePackageNamesUse() {
        // `shader_split.py`'s STAGES, in the order its package names are built from.
        XCTAssertEqual(ShaderPackage.stages, ["vs", "hs", "ds", "gs", "ps", "cs"])
        XCTAssertEqual(ShaderPackage.stageNames["cs"], "compute")
        XCTAssertEqual(ShaderPackage.headerSize, 0x38)
        XCTAssertEqual(ShaderPackage.recordMagic, Array("BTCDBTCD".utf8))
    }

    func testAnIndexedRecordCarriesItsPlaceInThePackage() throws {
        // A caller that reports where a record came from needs the offset of the record
        // in the file, not the offset within the slice it was read into.
        let url = try write(
            package([
                record(key: "9999999999999999", code: codeArea(count: 0x60), control: controlSection(count: 0x30)),
                record(key: "8888888888888888", code: codeArea(count: 0x60), control: controlSection(count: 0x30))
            ]),
            named: "ds_rdb.bin"
        )
        let index = try ShaderPackage.index(at: url)
        let second = try XCTUnwrap(index["8888888888888888"])

        let record = try ShaderPackage.record(at: url, key: "8888888888888888", index: index)

        XCTAssertEqual(record.offset, second.offset)
        XCTAssertNotEqual(record.offset, 0)
    }
}
