import XCTest

/// Tests for the extract stage end to end: a synthetic NSP goes in, files come
/// out, and the output is compared with what the fixture put in.
///
/// These are the tests that would catch a stage reporting success it did not
/// earn, because they check the files on disk rather than the stage's own note.
final class ExeFSExtractorTests: XCTestCase {

    private var directory: URL!
    private var output: URL!

    override func setUpWithError() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("SwitchForgeExtractTests-\(UUID().uuidString)", isDirectory: true)
        directory = root.appendingPathComponent("package", isDirectory: true)
        output = root.appendingPathComponent("ExeFS", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory.deletingLastPathComponent())
    }

    private let files: [(name: String, bytes: [UInt8])] = [
        ("main", (0..<0x280).map { UInt8($0 & 0xFF) }),
        ("main.npdm", (0..<0x100).map { UInt8(0xC0 &+ ($0 & 0x3F)) }),
        ("sdk", (0..<0x80).map { _ in 0x7E })
    ]

    // MARK: - The happy path

    func testExtractsEveryFileWithTheExactBytesThatWentIn() throws {
        let built = try SyntheticPackage.build(files: files, mode: .standardXTS)
        let result = try extract(built)

        XCTAssertEqual(result.files.count, files.count)
        XCTAssertEqual(result.totalBytes, files.reduce(0) { $0 + $1.bytes.count })
        XCTAssertEqual(result.dataBlocks, (built.pfs0Size + built.blockSize - 1) / built.blockSize)
        XCTAssertEqual(result.verifiedBytes, built.pfs0Size)
        XCTAssertTrue(result.keyLabel.contains("key_area_key_application_00"))

        // The bytes on disk are the bytes the fixture encrypted.
        for expected in files {
            let data = try Data(contentsOf: output.appendingPathComponent(expected.name))
            XCTAssertEqual([UInt8](data), expected.bytes, "\(expected.name) did not match")
        }
    }

    func testEveryStepIsReportedOnlyAfterItHappenedAndInOrder() throws {
        let built = try SyntheticPackage.build(files: files, mode: .standardXTS)
        let result = try extract(built)

        let titles = result.steps.map { $0.title }
        XCTAssertEqual(titles, [
            "Section 0 identified",
            "Section decrypted",
            "Master hash verified",
            "PFS0 metadata validated",
            "Data blocks verified",
            "Files written",
            "Files validated",
            "Published"
        ])
    }

    func testRightsIDNCAExtractsThroughTheTicket() throws {
        let built = try SyntheticPackage.build(files: files, mode: .rightsIDCTR)
        let result = try extract(built)

        XCTAssertTrue(result.steps.contains { $0.title == "Ticket matched" })
        XCTAssertTrue(result.keyLabel.contains("title key"))
        for expected in files {
            let data = try Data(contentsOf: output.appendingPathComponent(expected.name))
            XCTAssertEqual([UInt8](data), expected.bytes)
        }
    }

    // MARK: - Refusals, and that nothing is written

    func testWrongKeyWritesNothing() throws {
        let built = try SyntheticPackage.build(files: files, mode: .standardXTS)
        // A key file with the right names and the wrong bytes: the most likely
        // real-world failure.
        let wrongKeys = try KeySet.parse("""
        header_key = \(SyntheticPackage.hex(built.headerKey))
        key_area_key_application_00 = 000102030405060708090a0b0c0d0e0f
        titlekek_00 = \(SyntheticPackage.hex(built.titlekek))
        """)

        XCTAssertThrowsError(try run(built, keys: wrongKeys))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: output.path).isEmpty)
    }

    func testCorruptedDataWritesNothing() throws {
        let built = try SyntheticPackage.build(
            files: files, mode: .standardXTS, corruptLastDataByte: true
        )
        XCTAssertThrowsError(try extract(built)) { error in
            guard case NCADecryptor.Error.blockHashMismatch = error else {
                return XCTFail("expected blockHashMismatch, got \(error)")
            }
        }
        // The whole point: a damaged block must not leave a half-written ExeFS.
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: output.path).isEmpty)
    }

    func testUnsupportedHashTypeIsRefusedWithItsOwnMessage() throws {
        let built = try SyntheticPackage.build(files: files, mode: .standardXTS, hashType: 1)
        XCTAssertThrowsError(try extract(built)) { error in
            guard case ExeFSExtractor.Error.unsupportedFormat = error else {
                return XCTFail("expected unsupportedFormat, got \(error)")
            }
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: output.path).isEmpty)
    }

    func testMissingKeyAreaKeyIsReportedByItsName() throws {
        let built = try SyntheticPackage.build(files: files, mode: .standardXTS)
        let keys = try built.keySet(omitting: ["key_area_key_application_00"])

        XCTAssertThrowsError(try run(built, keys: keys)) { error in
            guard case NCADecryptor.Error.missingKeys(let names) = error else {
                return XCTFail("expected missingKeys, got \(error)")
            }
            XCTAssertTrue(names.contains("key_area_key_application_00"))
        }
    }

    // MARK: - Being stopped

    /// A build stopped before this stage began must not spend minutes decrypting a section
    /// nobody is waiting for. The check is the first thing `extract` does, so no byte of the
    /// package is read.
    func testACancelledExtractionReadsNothingAndWritesNothing() throws {
        let built = try SyntheticPackage.build(files: files, mode: .standardXTS)
        let url = try built.write(to: directory)
        let keys = try built.keySet()
        let scan = try PackageScanner.scan(url: url, keys: keys)
        let member = try XCTUnwrap(scan.programNCA)
        let header = try XCTUnwrap(member.header)

        XCTAssertThrowsError(try ExeFSExtractor.extract(
            package: url, scan: scan, member: member, header: header,
            keys: keys, output: output, isCancelled: { true }
        )) { error in
            guard case ExeFSExtractor.Error.cancelled(let done, let total) = error else {
                return XCTFail("expected cancelled, got \(error)")
            }
            XCTAssertEqual(done, 0)
            XCTAssertEqual(total, 0)
            XCTAssertTrue(
                error.localizedDescription.contains("Nothing was published"),
                error.localizedDescription
            )
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: output.path).isEmpty)
    }

    /// A stop that arrives while files are being written leaves no staging folder behind.
    /// A half-written `ExeFS.partial` would look like an extraction someone interrupted, and
    /// the next run would have to guess whether to trust it.
    func testAStopWhileWritingRemovesTheStagingFolder() throws {
        let built = try SyntheticPackage.build(files: files, mode: .standardXTS)
        let url = try built.write(to: directory)
        let keys = try built.keySet()
        let scan = try PackageScanner.scan(url: url, keys: keys)
        let member = try XCTUnwrap(scan.programNCA)
        let header = try XCTUnwrap(member.header)

        let staging = output.deletingLastPathComponent()
            .appendingPathComponent(output.lastPathComponent + ".partial", isDirectory: true)

        // The stop is asked for once before anything is read, and again before each file,
        // so counting the calls would cancel before the first write and test nothing. The
        // question the test is about is "a stop that arrives mid-write", so the answer is
        // keyed on what is actually on disk: no file staged yet means keep going.
        XCTAssertThrowsError(try ExeFSExtractor.extract(
            package: url, scan: scan, member: member, header: header,
            keys: keys, output: output,
            isCancelled: {
                let staged = (try? FileManager.default.contentsOfDirectory(atPath: staging.path)) ?? []
                return !staged.isEmpty
            }
        )) { error in
            guard case ExeFSExtractor.Error.cancelled(let done, let total) = error else {
                return XCTFail("expected cancelled, got \(error)")
            }
            XCTAssertEqual(done, 1, "one file was written before the stop was seen")
            XCTAssertEqual(total, files.count)
        }

        XCTAssertFalse(
            FileManager.default.fileExists(atPath: staging.path),
            "a stopped extraction must not leave a staging folder behind"
        )
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: output.path).isEmpty)
    }

    // MARK: - Helpers

    private func extract(_ built: SyntheticPackage.Built) throws -> ExeFSExtractor.Result {
        try run(built, keys: try built.keySet())
    }

    private func run(_ built: SyntheticPackage.Built, keys: KeySet) throws -> ExeFSExtractor.Result {
        let url = try built.write(to: directory)
        let scan = try PackageScanner.scan(url: url, keys: keys)
        let member = try XCTUnwrap(scan.programNCA)
        let header = try XCTUnwrap(member.header)
        return try ExeFSExtractor.extract(
            package: url, scan: scan, member: member, header: header, keys: keys, output: output
        )
    }
}
