import XCTest
import Foundation

/// Tests for the parts of the import path that guard against a damaged or
/// hostile package: PFS0 entry bounds, NCA header bounds, and `prod.keys`
/// parsing.
///
/// All of these use synthetic bytes. Nothing here is a real game dump, and a
/// pass does not mean a real NSP has been read.
final class PackageIntegrityTests: XCTestCase {

    private var directory: URL!

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("SwitchForgeIntegrity-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    private func reader(_ bytes: [UInt8]) -> (UInt64, Int) throws -> [UInt8] {
        { offset, length in
            guard offset <= UInt64(bytes.count) else { return [] }
            let start = Int(offset)
            let end = min(bytes.count, start + length)
            guard end >= start else { return [] }
            return Array(bytes[start..<end])
        }
    }

    // MARK: - PFS0 entry bounds

    func testEntryInsideTheContainerHasNoBoundsProblem() throws {
        let bytes = SyntheticPackage.makePFS0(files: [("a.nca", [1, 2, 3])])
        let container = try PFS0.read(reader: reader(bytes), fileSize: UInt64(bytes.count))
        XCTAssertNil(container.entries[0].boundsProblem)
    }

    /// An entry claiming more bytes than the container holds must be marked, not
    /// trusted. The file "has" the bytes of nothing here — this is the case where
    /// a damaged header asks for a read past the end of the package.
    func testEntryRunningPastTheEndOfTheContainerIsMarked() throws {
        var bytes = SyntheticPackage.makePFS0(files: [("a.nca", [1, 2, 3])])
        // Entry 0's size field: header 0x10, offset 8 within the entry.
        SyntheticPackage.put(&bytes, 0x18, SyntheticPackage.u64(0xFFFF_FFFF_FFFF_FFFF))

        let container = try PFS0.read(reader: reader(bytes), fileSize: UInt64(bytes.count))
        XCTAssertNotNil(container.entries[0].boundsProblem)
        // The entry is still listed, so the caller can say which member is broken.
        XCTAssertEqual(container.entries.count, 1)
    }

    /// An offset plus a size that overflows 64 bits is reported as an overflow
    /// rather than wrapping round to a small, plausible-looking range.
    func testEntryWhoseRangeOverflowsIsMarked() throws {
        var bytes = SyntheticPackage.makePFS0(files: [("a.nca", [1, 2, 3])])
        SyntheticPackage.put(&bytes, 0x10, SyntheticPackage.u64(0xFFFF_FFFF_FFFF_FFF0))
        SyntheticPackage.put(&bytes, 0x18, SyntheticPackage.u64(0x100))

        let container = try PFS0.read(reader: reader(bytes), fileSize: UInt64(bytes.count))
        XCTAssertNotNil(container.entries[0].boundsProblem)
    }

    /// Without a known file size the parser cannot check the end, and says nothing
    /// rather than guessing. The caller that does know the size must pass it.
    func testWithoutAFileSizeNoBoundsCheckIsClaimed() throws {
        var bytes = SyntheticPackage.makePFS0(files: [("a.nca", [1, 2, 3])])
        SyntheticPackage.put(&bytes, 0x18, SyntheticPackage.u64(0xFFFF_FFFF))
        let container = try PFS0.read(reader: reader(bytes))
        XCTAssertNil(container.entries[0].boundsProblem)
    }

    // MARK: - NCA header bounds

    func testHeaderIsRefusedWhenTheMemberIsShorterThanAHeader() throws {
        let built = try SyntheticPackage.build(files: [("main", [1, 2, 3])])
        let url = try built.write(to: directory)
        let reader = try FileRangeReader(url: url)
        defer { reader.close() }

        // The bytes are there — the next member follows — but this member says it
        // is too short to be an NCA, so they must not be read as one.
        XCTAssertThrowsError(try NCAHeader.read(
            reader: reader,
            offset: built.ncaOffsetInNSP,
            headerKey: built.headerKey,
            declaredSize: 0xBFF
        )) { error in
            guard case NCAHeader.Error.tooShort = error else {
                return XCTFail("expected tooShort, got \(error)")
            }
        }

        // Exactly 0xC00 is enough for the header itself.
        XCTAssertNoThrow(try NCAHeader.read(
            reader: reader,
            offset: built.ncaOffsetInNSP,
            headerKey: built.headerKey,
            declaredSize: 0xC00
        ))
    }

    // MARK: - The scanner

    /// An entry named `.nca` that is too short to hold a header is reported as
    /// such, and no decryption is claimed.
    func testShortEntryNamedNCAIsReportedRatherThanRead() throws {
        let nsp = SyntheticPackage.makePFS0(files: [("tiny.nca", [UInt8](repeating: 0x11, count: 0x400))])
        let url = directory.appendingPathComponent("tiny.nsp")
        try Data(nsp).write(to: url)

        let keys = try KeySet.parse("header_key = " + String(repeating: "00", count: 32))
        let scan = try PackageScanner.scan(url: url, keys: keys)

        XCTAssertEqual(scan.members.count, 1)
        XCTAssertFalse(scan.members[0].attempted)
        XCTAssertNil(scan.members[0].header)
        XCTAssertEqual(scan.ncas.count, 0)
        XCTAssertTrue(scan.members[0].headerError?.contains("shorter than an NCA header") == true)
    }

    /// A member whose declared range does not fit in the container is never read.
    func testEntryOutsideTheContainerIsNotAttempted() throws {
        var nsp = SyntheticPackage.makePFS0(files: [("fake.nca", [UInt8](repeating: 0x22, count: 0x1000))])
        SyntheticPackage.put(&nsp, 0x18, SyntheticPackage.u64(0xFFFF_FFFF))
        let url = directory.appendingPathComponent("bounds.nsp")
        try Data(nsp).write(to: url)

        let keys = try KeySet.parse("header_key = " + String(repeating: "00", count: 32))
        let scan = try PackageScanner.scan(url: url, keys: keys)

        XCTAssertEqual(scan.invalidBounds.count, 1)
        XCTAssertFalse(scan.members[0].attempted)
        XCTAssertNil(scan.members[0].header)
    }

    /// The Program NCA is found by its content type, not by being first and not by
    /// its name. A decoy that fails to decrypt must not stop the search.
    func testProgramNCAIsFoundAfterAFailedCandidate() throws {
        let built = try SyntheticPackage.build(files: [("main", [1, 2, 3])])
        let decoy = [UInt8](repeating: 0x5A, count: 0xC00)
        let nsp = SyntheticPackage.makePFS0(files: [
            ("aaa.nca", decoy),
            ("zzz.bin", built.nca)      // not even named `.nca`
        ])
        let url = directory.appendingPathComponent("decoy.nsp")
        try Data(nsp).write(to: url)

        let scan = try PackageScanner.scan(url: url, keys: try built.keySet())

        // Both were tried, so the suffix decided nothing.
        XCTAssertEqual(scan.candidates.count, 2)
        XCTAssertEqual(scan.failedCandidates.count, 1)
        XCTAssertEqual(scan.failedCandidates[0].name, "aaa.nca")
        XCTAssertEqual(scan.programNCA?.name, "zzz.bin")
        XCTAssertEqual(scan.titleID, UInt64(0x0100_0000_0000_0001))
    }

    /// The per-candidate diagnostic names files, offsets and lengths, and carries
    /// no key material.
    func testDiagnosticDescribesCandidatesWithoutKeyMaterial() throws {
        let built = try SyntheticPackage.build(files: [("main", [1, 2, 3])])
        let nsp = SyntheticPackage.makePFS0(files: [
            ("aaa.nca", [UInt8](repeating: 0x5A, count: 0xC00)),
            ("game.nca", built.nca)
        ])
        let url = directory.appendingPathComponent("diag.nsp")
        try Data(nsp).write(to: url)

        let scan = try PackageScanner.scan(url: url, keys: try built.keySet())
        let text = scan.diagnostic

        XCTAssertTrue(text.contains("aaa.nca"))
        XCTAssertTrue(text.contains("game.nca"))
        XCTAssertTrue(text.contains("Program"))
        // The totals line names the Program NCA, so a reader does not have to
        // infer which member was chosen.
        XCTAssertTrue(scan.census.contains("Program NCA game.nca"), scan.census)
        XCTAssertTrue(scan.census.contains("2 candidates"))
        XCTAssertFalse(text.contains(SyntheticPackage.hex(built.headerKey)))
        XCTAssertFalse(text.contains(SyntheticPackage.hex(built.sectionKey)))
    }

    // MARK: - prod.keys parsing

    func testNamesAreLowercasedAndValuesDecodedInOrder() throws {
        let keys = try KeySet.parse("HEADER_KEY = 000102030405060708090A0B0C0D0E0F"
            + "101112131415161718191A1B1C1D1E1F")
        XCTAssertEqual(try keys.headerKey(), Array(0...31).map { UInt8($0) })
    }

    func testCRLFLineEndingsParse() throws {
        let line = "header_key = " + String(repeating: "ab", count: 32)
        let keys = try KeySet.parse(line + "\r\nkey_area_key_application_00 = " + String(repeating: "cd", count: 16) + "\r\n")
        XCTAssertEqual(try keys.headerKey().count, 32)
        XCTAssertTrue(keys.hasKeyAreaKey(area: 0, revision: 0))
    }

    func testWhitespaceAroundNamesAndValuesIsIgnored() throws {
        let keys = try KeySet.parse("   header_key\t =  " + String(repeating: "ab", count: 32) + "   ")
        XCTAssertEqual(try keys.headerKey().count, 32)
    }

    func testCommentsAndBlankLinesAreSkipped() throws {
        let keys = try KeySet.parse("""
        # a comment
        ; another

        header_key = \(String(repeating: "ab", count: 32))
        """)
        XCTAssertEqual(try keys.headerKey().count, 32)
    }

    /// A value that is not hex is reported by name and not stored. The name is all
    /// that is ever recorded — never the value.
    func testInvalidHexIsReportedByNameAndNotStored() throws {
        let keys = try KeySet.parse("""
        header_key = not-hex-at-all
        key_area_key_application_00 = \(String(repeating: "cd", count: 16))
        """)
        XCTAssertEqual(keys.malformedNames, ["header_key"])
        XCTAssertTrue(keys.hasKeyAreaKey(area: 0, revision: 0))
        XCTAssertThrowsError(try keys.headerKey())
    }

    func testOddLengthAndEmptyValuesAreRejected() throws {
        let keys = try KeySet.parse("""
        header_key = abc
        key_area_key_application_00 =
        """)
        XCTAssertEqual(Set(keys.malformedNames), ["header_key", "key_area_key_application_00"])
    }

    /// A key of the wrong length parses as hex but is refused where it matters.
    func testAHeaderKeyOfTheWrongLengthIsRefused() throws {
        let keys = try KeySet.parse("header_key = 0011223344556677")
        XCTAssertTrue(keys.malformedNames.isEmpty)
        XCTAssertThrowsError(try keys.headerKey()) { error in
            guard case KeySet.Error.malformed(let name) = error else {
                return XCTFail("expected malformed, got \(error)")
            }
            XCTAssertEqual(name, "header_key")
        }
    }

    func testADuplicateNameIsReportedAndTheLastLineWins() throws {
        let keys = try KeySet.parse("""
        header_key = \(String(repeating: "00", count: 32))
        header_key = \(String(repeating: "ff", count: 32))
        """)
        XCTAssertEqual(keys.duplicateNames, ["header_key"])
        XCTAssertEqual(try keys.headerKey(), [UInt8](repeating: 0xFF, count: 32))
    }

    /// Nothing about a `KeySet` may print a value, in a log or a crash report.
    func testDescriptionCarriesNoKeyMaterial() throws {
        let keys = try KeySet.parse("header_key = " + String(repeating: "ab", count: 32))
        XCTAssertEqual(keys.description, "KeySet(1 keys)")
        XCTAssertFalse(keys.debugDescription.contains("abab"))
    }
}
