import XCTest
import Foundation
import CryptoKit

/// Tests for the module reader.
///
/// The fixtures are built here rather than taken from a dump: no game content may be
/// in this repository, and a synthetic module is the only way to drive every refusal
/// rule. The rules themselves are upstream's — `dm/tools/nso.py` in nxnative, which
/// follows Atmosphère's `ldr_process_creation.cpp` — so each test names the rule it
/// is exercising rather than only the outcome.
final class NSOTests: XCTestCase {

    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("nso-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    // MARK: - The fixture

    /// A well-formed module: three uncompressed segments, all three hashes set.
    ///
    /// `flags` defaults to 0x38, which is bits 3, 4 and 5 — the three "check this
    /// segment's hash" bits — with no compression bits set. That is the shape a
    /// module takes before anyone compresses it, and it lets a test change one field
    /// and leave the rest valid.
    private func makeModule(
        text: [UInt8] = [0x54, 0x45, 0x58, 0x54],
        rodata: [UInt8] = [0x52, 0x4F, 0x21, 0x21],
        data: [UInt8] = [0x44, 0x41, 0x54, 0x41],
        textStored: [UInt8]? = nil,
        flags: UInt32 = 0x38,
        buildID: [UInt8]? = nil
    ) -> (bytes: [UInt8], length: UInt64) {
        let storedText = textStored ?? text
        let textAt = 0x100
        let rodataAt = textAt + storedText.count
        let dataAt = rodataAt + rodata.count
        var bytes = [UInt8](repeating: 0, count: dataAt + data.count)

        bytes[0] = 0x4E; bytes[1] = 0x53; bytes[2] = 0x4F; bytes[3] = 0x30   // "NSO0"
        setU32(&bytes, 0x04, 1)
        setU32(&bytes, 0x0C, flags)

        setU32(&bytes, 0x10, UInt32(textAt))
        setU32(&bytes, 0x14, 0)
        setU32(&bytes, 0x18, UInt32(text.count))
        setU32(&bytes, 0x20, UInt32(rodataAt))
        setU32(&bytes, 0x24, 0x1000)
        setU32(&bytes, 0x28, UInt32(rodata.count))
        setU32(&bytes, 0x30, UInt32(dataAt))
        setU32(&bytes, 0x34, 0x2000)
        setU32(&bytes, 0x38, UInt32(data.count))
        setU32(&bytes, 0x3C, 0x100)                                  // bss, a size only

        // Stored sizes, which are the file's own count for a compressed segment.
        setU32(&bytes, 0x60, UInt32(storedText.count))
        setU32(&bytes, 0x64, UInt32(rodata.count))
        setU32(&bytes, 0x68, UInt32(data.count))

        let identifier = buildID ?? Array(0..<0x20).map { UInt8($0) }
        for (index, byte) in identifier.enumerated() where index < 0x20 {
            bytes[0x40 + index] = byte
        }

        // The hash slots hold the SHA-256 of the *decompressed* segment, which is
        // what the loader checks after it has decoded one.
        for (index, segment) in [text, rodata, data].enumerated() {
            let digest = Array(SHA256.hash(data: Data(segment)))
            let at = 0xA0 + index * 0x20
            bytes.replaceSubrange(at..<(at + 0x20), with: digest)
        }

        bytes.replaceSubrange(textAt..<(textAt + storedText.count), with: storedText)
        bytes.replaceSubrange(rodataAt..<(rodataAt + rodata.count), with: rodata)
        bytes.replaceSubrange(dataAt..<(dataAt + data.count), with: data)

        return (bytes, UInt64(bytes.count))
    }

    private func setU32(_ bytes: inout [UInt8], _ at: Int, _ value: UInt32) {
        bytes[at] = UInt8(truncatingIfNeeded: value)
        bytes[at + 1] = UInt8(truncatingIfNeeded: value >> 8)
        bytes[at + 2] = UInt8(truncatingIfNeeded: value >> 16)
        bytes[at + 3] = UInt8(truncatingIfNeeded: value >> 24)
    }

    private func writeFile(_ bytes: [UInt8], name: String = "main") throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data(bytes).write(to: url)
        return url
    }

    // MARK: - What the header says

    func testAWellFormedModuleParsesWithItsThreeSegments() throws {
        let fixture = makeModule()
        let header = try NSO.header(fixture.bytes, fileLength: fixture.length)

        XCTAssertEqual(header.segments.map { $0.name }, ["text", "rodata", "data"])
        XCTAssertEqual(header.segments.map { $0.size }, [4, 4, 4])
        XCTAssertEqual(header.segments.map { $0.memoryOffset }, [0, 0x1000, 0x2000])
        XCTAssertEqual(header.bssSize, 0x100)
        XCTAssertEqual(header.compressedSegments.count, 0)
        XCTAssertEqual(header.segments.filter { $0.hashed }.count, 3)
        XCTAssertFalse(header.usesZstd)
        XCTAssertEqual(header.imageBytes, 12)
    }

    /// The build ID is the first 0x10 bytes of the 0x20-byte module ID, which is how
    /// the game tables spell it: `main=294d920907e88881…` is 32 hex characters.
    func testTheBuildIDIsTheFirstSixteenBytesOfTheModuleID() throws {
        var identifier = [UInt8](repeating: 0, count: 0x20)
        // 294d920907e888814f9040550861fdf5, the build ID a real game's table carries.
        let known: [UInt8] = [
            0x29, 0x4d, 0x92, 0x09, 0x07, 0xe8, 0x88, 0x81,
            0x4f, 0x90, 0x40, 0x55, 0x08, 0x61, 0xfd, 0xf5
        ]
        for (index, byte) in known.enumerated() { identifier[index] = byte }
        for index in 0x10..<0x20 { identifier[index] = 0xEE }

        let fixture = makeModule(buildID: identifier)
        let header = try NSO.header(fixture.bytes, fileLength: fixture.length)

        XCTAssertEqual(header.buildID, "294d920907e888814f9040550861fdf5")
        XCTAssertEqual(header.buildID.count, 32)
        XCTAssertTrue(header.fullModuleID.hasPrefix("294d920907e88881"))
        XCTAssertEqual(header.fullModuleID.count, 64)
        XCTAssertFalse(
            header.buildID.contains("ee"),
            "the build ID must be the first 0x10 bytes only; the rest of the module ID is not part of it"
        )
    }

    // MARK: - The refusals, one rule at a time

    func testSomethingThatIsNotAModuleIsRefused() {
        var fixture = makeModule()
        fixture.bytes[0] = 0x4E; fixture.bytes[1] = 0x52; fixture.bytes[2] = 0x4F; fixture.bytes[3] = 0x30
        XCTAssertThrowsError(try NSO.header(fixture.bytes, fileLength: fixture.length)) { error in
            guard case NSO.Error.notAModule = error else {
                return XCTFail("expected notAModule, got \(error)")
            }
        }
    }

    func testAHeaderThatIsCutShortIsRefused() {
        let fixture = makeModule()
        XCTAssertThrowsError(try NSO.header(Array(fixture.bytes.prefix(0x80)), fileLength: fixture.length)) { error in
            guard case NSO.Error.tooShort = error else {
                return XCTFail("expected tooShort, got \(error)")
            }
        }
    }

    /// The loader maps the image at the offsets the header gives, and the entry point
    /// is an offset into an image that starts at 0.
    func testTextMustBeAtZero() {
        var fixture = makeModule()
        setU32(&fixture.bytes, 0x14, 0x1000)
        XCTAssertThrowsError(try NSO.header(fixture.bytes, fileLength: fixture.length)) { error in
            guard case NSO.Error.textNotAtZero = error else {
                return XCTFail("expected textNotAtZero, got \(error)")
            }
        }
    }

    func testEveryMemoryOffsetMustBePageAligned() {
        var fixture = makeModule()
        setU32(&fixture.bytes, 0x24, 0x1001)
        XCTAssertThrowsError(try NSO.header(fixture.bytes, fileLength: fixture.length)) { error in
            guard case NSO.Error.segmentMisaligned = error else {
                return XCTFail("expected segmentMisaligned, got \(error)")
            }
        }
    }

    /// A gap between segments is legal; an overlap is not.
    func testRodataMayNotOverlapTheTextBeforeIt() {
        var fixture = makeModule()
        setU32(&fixture.bytes, 0x24, 0)                 // same address as text
        XCTAssertThrowsError(try NSO.header(fixture.bytes, fileLength: fixture.length)) { error in
            guard case NSO.Error.segmentsOverlap = error else {
                return XCTFail("expected segmentsOverlap, got \(error)")
            }
        }

        // A gap of a whole page is accepted, which is the case the rule allows.
        var spaced = makeModule()
        setU32(&spaced.bytes, 0x24, 0x2000)
        setU32(&spaced.bytes, 0x34, 0x4000)
        XCTAssertNoThrow(try NSO.header(spaced.bytes, fileLength: spaced.length))
    }

    /// A truncated download is the common way a module arrives damaged, and the
    /// segments sit past the end of the header.
    func testASegmentPastTheEndOfTheFileIsRefused() {
        let fixture = makeModule()
        let short = fixture.length - 4
        XCTAssertThrowsError(try NSO.header(fixture.bytes, fileLength: short)) { error in
            guard case NSO.Error.segmentOutsideFile = error else {
                return XCTFail("expected segmentOutsideFile, got \(error)")
            }
        }
    }

    /// Horizon reads a segment's size as `s32`, so a size with the top bit set is
    /// damage rather than a two-gigabyte module.
    func testASegmentSizeAboveTheSignedRangeIsRefused() {
        var fixture = makeModule()
        setU32(&fixture.bytes, 0x28, 0x8000_0000)
        XCTAssertThrowsError(try NSO.header(fixture.bytes, fileLength: fixture.length)) { error in
            guard case NSO.Error.segmentTooLarge = error else {
                return XCTFail("expected segmentTooLarge, got \(error)")
            }
        }
    }

    /// The bound that stops a small file claiming gigabytes: an LZ4 block produces at
    /// most 255 bytes per stored byte, so 4 stored bytes cannot become 0x10000.
    func testASegmentClaimingMoreThanLZ4CouldProduceIsRefused() {
        var fixture = makeModule(flags: 0x39)            // text compressed, hashes on
        setU32(&fixture.bytes, 0x18, 0x10_000)           // decompressed size
        setU32(&fixture.bytes, 0x60, 4)                  // stored size
        XCTAssertThrowsError(try NSO.header(fixture.bytes, fileLength: fixture.length)) { error in
            guard case NSO.Error.impossibleCompression = error else {
                return XCTFail("expected impossibleCompression, got \(error)")
            }
        }
    }

    func testACompressedSegmentStoredLargerThanItLoadsIsRefused() {
        var fixture = makeModule(flags: 0x39)
        setU32(&fixture.bytes, 0x18, 2)                  // decompressed size
        setU32(&fixture.bytes, 0x60, 4)                  // stored size, larger
        XCTAssertThrowsError(try NSO.header(fixture.bytes, fileLength: fixture.length)) { error in
            guard case NSO.Error.storedLargerThanLoaded = error else {
                return XCTFail("expected storedLargerThanLoaded, got \(error)")
            }
        }
    }

    // MARK: - Reading the whole module

    func testLoadDecompressesNothingAndKeepsEverySegment() throws {
        let fixture = makeModule()
        let url = try writeFile(fixture.bytes)

        let module = try NSO.load(url: url)
        XCTAssertEqual(module.decompressed, [])
        XCTAssertEqual(module.hashesVerified, ["text", "rodata", "data"])
        XCTAssertEqual(module.image.count, 0x2004)
        // Text at 0, rodata at 0x1000, data at 0x2000, and zeros in the gaps.
        XCTAssertEqual(Array(module.image[0..<4]), [0x54, 0x45, 0x58, 0x54])
        XCTAssertEqual(Array(module.image[4..<0x1000]), [UInt8](repeating: 0, count: 0xFFC))
        XCTAssertEqual(Array(module.image[0x1000..<0x1004]), [0x52, 0x4F, 0x21, 0x21])
        XCTAssertEqual(Array(module.image[0x2000..<0x2004]), [0x44, 0x41, 0x54, 0x41])
    }

    /// A hash in the header that does not match the segment is the only check that
    /// catches damage of the right size.
    func testASegmentThatDoesNotMatchItsHashIsRefused() throws {
        var fixture = makeModule()
        // Flip one byte of the text segment's payload, leaving every size alone.
        fixture.bytes[0x100] = fixture.bytes[0x100] ^ 0xFF
        let url = try writeFile(fixture.bytes)

        XCTAssertThrowsError(try NSO.load(url: url)) { error in
            guard case NSO.Error.hashMismatch(let name) = error else {
                return XCTFail("expected hashMismatch, got \(error)")
            }
            XCTAssertEqual(name, "text")
        }
    }

    /// A module with the hash bits cleared is not checked, which is what Horizon does
    /// for a module that has been modified.
    func testAModuleWithTheHashBitsClearedIsReadWithoutCheckingThem() throws {
        let fixture = makeModule(flags: 0)               // nothing compressed, nothing hashed
        let url = try writeFile(fixture.bytes)

        let module = try NSO.load(url: url)
        XCTAssertEqual(module.hashesVerified, [])
        XCTAssertEqual(Array(module.image[0..<4]), [0x54, 0x45, 0x58, 0x54])
    }

    /// A raw LZ4 block, written out by hand so the check does not rest on the encoder
    /// that would normally produce it. Two sequences, and the last one is literals only,
    /// as the format requires of a block's final sequence:
    ///
    /// - token `0x11`: one literal, `41`; a match of length 1+4 = 5 at distance 1, `01 00`
    ///   — six `A`s so far;
    /// - token `0x50`: five literals, `41 41 41 41 41` — eleven `A`s in all.
    func testALZ4CompressedSegmentIsDecompressed() throws {
        let block: [UInt8] = [0x11, 0x41, 0x01, 0x00, 0x50, 0x41, 0x41, 0x41, 0x41, 0x41]
        let plain = [UInt8](repeating: 0x41, count: 11)
        let fixture = makeModule(text: plain, textStored: block, flags: 0x39)
        let url = try writeFile(fixture.bytes)

        let module = try NSO.load(url: url)
        XCTAssertEqual(module.decompressed, ["text"])
        XCTAssertEqual(module.hashesVerified, ["text", "rodata", "data"])
        XCTAssertEqual(Array(module.image[0..<11]), plain)
    }

    /// Nintendo's zstd variant is a decoder this project does not have, so a segment
    /// that declares it is refused by name rather than guessed at.
    func testAZstdSegmentIsRefusedByName() throws {
        let fixture = makeModule(flags: 0xB9)            // bit 7 and the hash bits, text compressed
        let url = try writeFile(fixture.bytes)

        XCTAssertThrowsError(try NSO.load(url: url)) { error in
            guard case NSO.Error.zstdSegment(let name) = error else {
                return XCTFail("expected zstdSegment, got \(error)")
            }
            XCTAssertEqual(name, "text")
        }
    }

    /// The header alone is what the extract stage reads on a phone, so it has to work
    /// from a real file as well as from bytes.
    func testTheHeaderCanBeReadFromAFile() throws {
        let fixture = makeModule()
        let url = try writeFile(fixture.bytes)
        let header = try NSO.readHeader(url: url)
        XCTAssertTrue(header.buildID.hasPrefix("000102030405"), header.buildID)
        XCTAssertEqual(header.segments.count, 3)
    }
}
