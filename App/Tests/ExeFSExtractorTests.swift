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
            "Published",
            // The fixture's `main` is counting bytes, not an NSO, so the module step
            // runs and reports that its header did not parse. That is the step doing
            // its job: it is recorded, it does not throw, and the extraction is still
            // reported as the success it was. A real module produces
            // "Module identified" here instead, and `NSOTests` drives that path.
            "Module header not read"
        ])

        // The step is not decorative: it says which file and why.
        let module = try XCTUnwrap(result.steps.last)
        XCTAssertTrue(module.detail.contains("main"), module.detail)
        XCTAssertTrue(module.detail.contains("NSO"), module.detail)
        XCTAssertNil(result.moduleBuildID, "counting bytes cannot yield a build ID")
        XCTAssertNotNil(result.moduleProblem, "the reason must be kept, not swallowed")
    }

    /// A module step that fails must never turn a good extraction into a failure: the
    /// files are on disk and verified, and the build ID is a fact about them, not a
    /// condition of their being extracted.
    func testAModuleThatCannotBeReadStillLeavesTheExtractionSuccessful() throws {
        let built = try SyntheticPackage.build(files: files, mode: .standardXTS)
        let result = try extract(built)

        XCTAssertEqual(result.files.count, files.count)
        for expected in files {
            let data = try Data(contentsOf: output.appendingPathComponent(expected.name))
            XCTAssertEqual([UInt8](data), expected.bytes)
        }
        XCTAssertNil(result.moduleBuildID)
    }

    /// The path a real dump takes: an ExeFS whose `main` is an NSO, read after it is
    /// published, so the build ID every per-game patch is keyed by reaches the build.
    ///
    /// The module here is synthetic and minimal — uncompressed, hash bits clear, three
    /// tiny segments — because no game content may be in this repository. What it
    /// proves is the join: the extractor writes `main`, reads its header back from the
    /// published folder, and reports the ID in the step and in the result.
    func testAnExeFSWhoseMainIsAnNSOReportsTheBuildID() throws {
        let buildID: [UInt8] = [
            0x29, 0x4d, 0x92, 0x09, 0x07, 0xe8, 0x88, 0x81,
            0x4f, 0x90, 0x40, 0x55, 0x08, 0x61, 0xfd, 0xf5
        ]
        let module = makeNSO(buildID: buildID)
        let built = try SyntheticPackage.build(
            files: [
                (name: "main", bytes: module),
                (name: "sdk", bytes: (0..<0x80).map { _ in 0x7E })
            ],
            mode: .standardXTS
        )
        let result = try extract(built)

        XCTAssertEqual(result.moduleBuildID, "294d920907e888814f9040550861fdf5")
        XCTAssertNil(result.moduleProblem)
        let titles = result.steps.map { $0.title }
        XCTAssertEqual(titles.last, "Module identified", "the step must say it read the module")
        XCTAssertTrue(try XCTUnwrap(result.steps.last).detail.contains("294d920907e88881"))
    }

    /// A minimal `NSO0`: three segments, no compression, no hashes asked for, text at 0.
    ///
    /// Every rule `NSO.header` checks is satisfied, because this is meant to exercise
    /// the reader rather than the refusals — those have their own file, `NSOTests`.
    private func makeNSO(buildID: [UInt8]) -> [UInt8] {
        let text: [UInt8] = [0x54, 0x45, 0x58, 0x54, 0x30, 0x30, 0x30, 0x30]
        let rodata: [UInt8] = [0x52, 0x4F, 0x21, 0x21]
        let data: [UInt8] = [0x44, 0x41, 0x54, 0x41]
        let textAt = 0x100
        let rodataAt = textAt + text.count
        let dataAt = rodataAt + rodata.count
        var bytes = [UInt8](repeating: 0, count: dataAt + data.count)

        bytes[0] = 0x4E; bytes[1] = 0x53; bytes[2] = 0x4F; bytes[3] = 0x30     // "NSO0"
        putU32(&bytes, 0x04, 1)
        putU32(&bytes, 0x0C, 0)                                               // no compression, no hashes

        putU32(&bytes, 0x10, UInt32(textAt))
        putU32(&bytes, 0x14, 0)
        putU32(&bytes, 0x18, UInt32(text.count))
        putU32(&bytes, 0x20, UInt32(rodataAt))
        putU32(&bytes, 0x24, 0x1000)
        putU32(&bytes, 0x28, UInt32(rodata.count))
        putU32(&bytes, 0x30, UInt32(dataAt))
        putU32(&bytes, 0x34, 0x2000)
        putU32(&bytes, 0x38, UInt32(data.count))

        for (index, byte) in buildID.enumerated() where index < 0x10 {
            bytes[0x40 + index] = byte
        }
        for index in 0x10..<0x20 { bytes[0x40 + index] = 0xEE }

        bytes.replaceSubrange(textAt..<(textAt + text.count), with: text)
        bytes.replaceSubrange(rodataAt..<(rodataAt + rodata.count), with: rodata)
        bytes.replaceSubrange(dataAt..<(dataAt + data.count), with: data)
        return bytes
    }

    private func putU32(_ bytes: inout [UInt8], _ at: Int, _ value: UInt32) {
        bytes[at] = UInt8(truncatingIfNeeded: value)
        bytes[at + 1] = UInt8(truncatingIfNeeded: value >> 8)
        bytes[at + 2] = UInt8(truncatingIfNeeded: value >> 16)
        bytes[at + 3] = UInt8(truncatingIfNeeded: value >> 24)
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
