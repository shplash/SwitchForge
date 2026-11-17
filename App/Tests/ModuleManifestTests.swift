import XCTest
@testable import SwitchForge

final class ModuleManifestTests: XCTestCase {

    private let mainBuildID = "294d920907e888814f9040550861fdf5"
    private let sdkBuildID = "f118ae1c2e7728471aaf1a0d58484968"

    private func image(sectionLength: UInt64 = 0x14000) -> ModuleManifest.Image {
        ModuleManifest.Image(modules: [
            ModuleManifest.Module(
                name: "main",
                buildID: mainBuildID,
                imageBase: 0,
                imageSize: 0x8040,
                textEnd: 0x7F00,
                patchOffset: 0x8000,
                pieces: [
                    .init(section: "__dmmainx0", offset: 0, length: 0x8000, executable: true),
                    .init(section: "__img", offset: 0x8000, length: 0x40, executable: false)
                ]
            ),
            ModuleManifest.Module(
                name: "sdk",
                buildID: sdkBuildID,
                imageBase: 0xC000,
                imageSize: 0x4000,
                textEnd: 0x3F00,
                patchOffset: 0x4000,
                pieces: [
                    .init(section: "__dmsdkx0", offset: 0xC000, length: 0x4000, executable: true)
                ]
            )
        ])
    }

    private func section() -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 0x14000)
        for index in 0..<0x8000 { bytes[index] = UInt8(truncatingIfNeeded: index) }
        for index in 0x8000..<0x8040 { bytes[index] = 0xAB }
        for index in 0xC000..<0x10000 { bytes[index] = 0xCD }
        return bytes
    }

    func testRoundTripKeepsEveryModuleInLoadOrder() throws {
        let original = image()
        let encoded = try ModuleManifest.write(original)
        let decoded = try ModuleManifest.read(encoded, sectionLength: 0x14000)
        XCTAssertEqual(decoded, original)
        XCTAssertEqual(decoded.names, ["main", "sdk"])
        XCTAssertEqual(decoded.module(named: "sdk")?.buildID, sdkBuildID)
        XCTAssertEqual(decoded.module(named: "main")?.pieces.first?.executable, true)
        XCTAssertEqual(decoded.module(named: "main")?.pieces.last?.executable, false)
    }

    func testTheHeaderIsTheSizeItsCountsGive() throws {
        let encoded = try ModuleManifest.write(image())
        let pieces = image().modules.reduce(0) { $0 + $1.pieces.count }
        XCTAssertEqual(
            encoded.count,
            ModuleManifest.headerBytes + 2 * ModuleManifest.moduleRecordBytes + pieces * ModuleManifest.pieceRecordBytes
        )
    }

    func testAModuleIsItsPiecesReassembled() throws {
        let bytes = section()
        let manifest = image()
        let main = try XCTUnwrap(manifest.module(named: "main"))
        let rebuilt = manifest.bytes(of: main, in: bytes)
        XCTAssertEqual(rebuilt.count, Int(main.imageSize))
        XCTAssertEqual(rebuilt[0], 0)
        XCTAssertEqual(rebuilt[0x7FFF], UInt8(truncatingIfNeeded: 0x7FFF))
        XCTAssertEqual(Array(rebuilt[0x8000..<0x8040]), [UInt8](repeating: 0xAB, count: 0x40))
    }

    func testASectionShorterThanItsManifestIsRefused() throws {
        let encoded = try ModuleManifest.write(image())
        XCTAssertThrowsError(try ModuleManifest.read(encoded, sectionLength: 0x1000)) { error in
            guard case ModuleManifest.Failure.headerOutsideSection = error else {
                return XCTFail("expected headerOutsideSection, found \(error)")
            }
        }
    }

    func testAFileThatIsNotAManifestIsNamed() {
        var bytes = [UInt8](repeating: 0, count: 64)
        bytes.replaceSubrange(0..<8, with: Array("NOTAMOD!".utf8))
        XCTAssertThrowsError(try ModuleManifest.read(bytes, sectionLength: 64)) { error in
            XCTAssertEqual(error as? ModuleManifest.Failure, .badMagic("NOTAMOD!"))
        }
        XCTAssertThrowsError(try ModuleManifest.read([1, 2, 3], sectionLength: 3)) { error in
            XCTAssertEqual(error as? ModuleManifest.Failure, .tooShort(3))
        }
    }

    func testAnotherVersionIsRefusedRatherThanGuessed() throws {
        var encoded = try ModuleManifest.write(image())
        encoded[8] = 9
        XCTAssertThrowsError(try ModuleManifest.read(encoded, sectionLength: 0x14000)) { error in
            XCTAssertEqual(error as? ModuleManifest.Failure, .badVersion(9))
        }
    }

    func testAHeaderThatDoesNotMatchItsCountsIsRefused() throws {
        var encoded = try ModuleManifest.write(image())
        encoded[20] = 3
        XCTAssertThrowsError(try ModuleManifest.read(encoded, sectionLength: 0x14000)) { error in
            guard case ModuleManifest.Failure.headerSizeMismatch = error else {
                return XCTFail("expected headerSizeMismatch, found \(error)")
            }
        }
    }

    func testTwoModulesOfTheSameNameAreRefused() {
        var duplicated = image()
        duplicated.modules[1].name = "main"
        XCTAssertThrowsError(try ModuleManifest.write(duplicated)) { error in
            XCTAssertEqual(error as? ModuleManifest.Failure, .duplicateName("main"))
        }
    }

    func testAModuleThatIsNotOnAPageIsRefused() {
        var off = image()
        off.modules[1].imageBase = 0xC100
        for index in off.modules[1].pieces.indices { off.modules[1].pieces[index].offset += 0x100 }
        XCTAssertThrowsError(try ModuleManifest.write(off)) { error in
            XCTAssertEqual(error as? ModuleManifest.Failure, .misalignedImage(name: "sdk", base: 0xC100))
        }
    }

    func testAPieceThatIsNotOnAnInstructionIsRefused() {
        var off = image()
        off.modules[0].pieces[1].offset += 2
        XCTAssertThrowsError(try ModuleManifest.write(off)) { error in
            XCTAssertEqual(
                error as? ModuleManifest.Failure,
                .misalignedPiece(module: "main", section: "__img", offset: 0x8002)
            )
        }
    }

    func testModuleImagesThatOverlapAreRefused() {
        var overlapping = image()
        overlapping.modules[1].imageBase = 0x4000
        overlapping.modules[1].pieces = [.init(section: "__dmsdkx0", offset: 0x4000, length: 0x4000, executable: true)]
        XCTAssertThrowsError(try ModuleManifest.write(overlapping)) { error in
            guard case ModuleManifest.Failure.overlappingPieces = error else {
                return XCTFail("expected overlappingPieces, found \(error)")
            }
        }
    }

    func testAPiecePastTheEndOfTheSectionIsRefused() {
        var past = image()
        past.modules[1].imageSize = 0x8000
        past.modules[1].pieces[0].length = 0x8000
        XCTAssertThrowsError(try ModuleManifest.write(past)) { error in
            guard case ModuleManifest.Failure.pieceOutsideSection = error else {
                return XCTFail("expected pieceOutsideSection, found \(error)")
            }
        }
    }

    func testAnImageSizeThatDoesNotAddUpIsRefused() {
        var wrong = image()
        wrong.modules[0].imageSize += 0x40
        XCTAssertThrowsError(try ModuleManifest.write(wrong)) { error in
            guard case ModuleManifest.Failure.imageSizeMismatch = error else {
                return XCTFail("expected imageSizeMismatch, found \(error)")
            }
        }
    }

    func testAPatchAreaBeforeTheTextIsRefused() {
        var backwards = image()
        backwards.modules[0].patchOffset = 0x7000
        XCTAssertThrowsError(try ModuleManifest.write(backwards)) { error in
            XCTAssertEqual(
                error as? ModuleManifest.Failure,
                .textAfterPatch(name: "main", textEnd: 0x7F00, patchOffset: 0x7000)
            )
        }
    }

    func testAPatchAreaPastTheImageIsRefused() {
        var past = image()
        past.modules[0].patchOffset = 0x9000
        XCTAssertThrowsError(try ModuleManifest.write(past)) { error in
            XCTAssertEqual(
                error as? ModuleManifest.Failure,
                .patchBeyondImage(name: "main", patchOffset: 0x9000, imageSize: 0x8040)
            )
        }
    }

    func testAModuleWithNoBuildIDIsRefused() {
        var nameless = image()
        nameless.modules[0].buildID = ""
        XCTAssertThrowsError(try ModuleManifest.write(nameless)) { error in
            XCTAssertEqual(error as? ModuleManifest.Failure, .badBuildID("main"))
        }
    }

    func testANameThatFillsItsFieldIsRefusedOnReading() throws {
        var encoded = try ModuleManifest.write(image())
        let base = ModuleManifest.headerBytes
        for index in 0..<ModuleManifest.nameBytes { encoded[base + index] = UInt8(ascii: "x") }
        XCTAssertThrowsError(try ModuleManifest.read(encoded, sectionLength: 0x14000)) { error in
            XCTAssertEqual(error as? ModuleManifest.Failure, .nameTooLong(0))
        }
    }

    func testAPieceIndexPastThePiecesIsRefused() throws {
        var encoded = try ModuleManifest.write(image())
        encoded[ModuleManifest.headerBytes + 36] = 9
        XCTAssertThrowsError(try ModuleManifest.read(encoded, sectionLength: 0x14000)) { error in
            guard case ModuleManifest.Failure.pieceIndexOutOfRange = error else {
                return XCTFail("expected pieceIndexOutOfRange, found \(error)")
            }
        }
    }

    func testMoreModulesThanASectionCanHoldAreRefused() throws {
        let many = ModuleManifest.Image(modules: (0...ModuleManifest.maxModules).map { index in
            ModuleManifest.Module(
                name: "m\(index)",
                buildID: mainBuildID,
                imageBase: UInt64(index) * ModuleManifest.pageAlignment,
                imageSize: ModuleManifest.pageAlignment,
                textEnd: 0x3F00,
                patchOffset: 0x4000,
                pieces: [.init(
                    section: "__dmm\(index)x0",
                    offset: UInt64(index) * ModuleManifest.pageAlignment,
                    length: ModuleManifest.pageAlignment,
                    executable: true
                )]
            )
        })
        XCTAssertThrowsError(try ModuleManifest.write(many)) { error in
            guard case ModuleManifest.Failure.badCounts = error else {
                return XCTFail("expected badCounts, found \(error)")
            }
        }
    }

    func testAnEmptyManifestRoundTrips() throws {
        let empty = ModuleManifest.Image(modules: [])
        let encoded = try ModuleManifest.write(empty)
        XCTAssertEqual(encoded.count, ModuleManifest.headerBytes)
        XCTAssertEqual(try ModuleManifest.read(encoded, sectionLength: UInt64(ModuleManifest.headerBytes)), empty)
    }
}
