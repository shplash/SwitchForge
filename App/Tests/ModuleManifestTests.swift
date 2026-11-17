import XCTest

final class ModuleManifestTests: XCTestCase {

    private let mainBuildID = "294d920907e888814f9040550861fdf5"
    private let sdkBuildID = "f118ae1c2e7728471aaf1a0d58484968"
    private let sectionLength: UInt64 = 0x18000

    private func image() -> ModuleManifest.Image {
        ModuleManifest.Image(modules: [
            ModuleManifest.Module(
                name: "main",
                buildID: mainBuildID,
                imageBase: 0x4000,
                imageSize: 0x8040,
                textEnd: 0x7F00,
                patchOffset: 0x8000,
                pieces: [
                    .init(section: "__dmmainx0", offset: 0x4000, length: 0x8000, executable: true),
                    .init(section: "__img", offset: 0xC000, length: 0x40, executable: false)
                ]
            ),
            ModuleManifest.Module(
                name: "sdk",
                buildID: sdkBuildID,
                imageBase: 0x10000,
                imageSize: 0x4000,
                textEnd: 0x3F00,
                patchOffset: 0x4000,
                pieces: [
                    .init(section: "__dmsdkx0", offset: 0x10000, length: 0x4000, executable: true)
                ]
            )
        ])
    }

    private func section() -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: Int(sectionLength))
        for index in 0x4000..<0xC000 { bytes[index] = UInt8(truncatingIfNeeded: index) }
        for index in 0xC000..<0xC040 { bytes[index] = 0xAB }
        for index in 0x10000..<0x14000 { bytes[index] = 0xCD }
        return bytes
    }

    private var moduleBase: Int { ModuleManifest.headerBytes }
    private func moduleField(_ index: Int, _ offset: Int) -> Int {
        moduleBase + index * ModuleManifest.moduleRecordBytes + offset
    }
    private func pieceField(_ index: Int, _ offset: Int) -> Int {
        ModuleManifest.headerBytes + 2 * ModuleManifest.moduleRecordBytes + index * ModuleManifest.pieceRecordBytes + offset
    }

    // MARK: - A manifest that is right

    func testRoundTripKeepsEveryModuleInLoadOrder() throws {
        let original = image()
        let decoded = try ModuleManifest.read(try ModuleManifest.write(original), sectionLength: sectionLength)
        XCTAssertEqual(decoded, original)
        XCTAssertEqual(decoded.names, ["main", "sdk"])
        XCTAssertEqual(decoded.module(named: "sdk")?.buildID, sdkBuildID)
        XCTAssertEqual(decoded.module(named: "main")?.pieces.first?.executable, true)
        XCTAssertEqual(decoded.module(named: "main")?.pieces.last?.executable, false)
    }

    func testTheHeaderIsTheSizeItsCountsGive() throws {
        let encoded = try ModuleManifest.write(image())
        XCTAssertEqual(encoded.count, ModuleManifest.encodedSize(modules: 2, pieces: 3))
        XCTAssertLessThanOrEqual(encoded.count, Int(ModuleManifest.manifestRegion))
    }

    func testAnEmptyManifestRoundTrips() throws {
        let empty = ModuleManifest.Image(modules: [])
        let encoded = try ModuleManifest.write(empty)
        XCTAssertEqual(encoded.count, ModuleManifest.headerBytes)
        XCTAssertEqual(try ModuleManifest.read(encoded, sectionLength: ModuleManifest.manifestRegion), empty)
    }

    func testAModuleIsItsPiecesReassembled() throws {
        let bytes = section()
        let manifest = image()
        let main = try XCTUnwrap(manifest.module(named: "main"))
        let rebuilt = manifest.bytes(of: main, in: bytes)
        XCTAssertEqual(rebuilt.count, Int(main.imageSize))
        XCTAssertEqual(rebuilt[0], UInt8(truncatingIfNeeded: 0x4000))
        XCTAssertEqual(rebuilt[0x8000 - 1], UInt8(truncatingIfNeeded: 0xBFFF))
        XCTAssertEqual(Array(rebuilt[0x8000..<0x8040]), [UInt8](repeating: 0xAB, count: 0x40))
    }

    // MARK: - The reserved region

    func testNoPieceMayStartInsideTheManifestRegion() {
        var inside = image()
        inside.modules[0].pieces[1].offset = 0x800
        XCTAssertThrowsError(try ModuleManifest.write(inside)) { error in
            XCTAssertEqual(
                error as? ModuleManifest.Failure,
                .pieceInsideManifest(module: "main", section: "__img", offset: 0x800)
            )
        }
    }

    func testASectionShorterThanTheManifestRegionIsRefused() throws {
        let encoded = try ModuleManifest.write(image())
        XCTAssertThrowsError(try ModuleManifest.read(encoded, sectionLength: 0x800)) { error in
            guard case ModuleManifest.Failure.headerOutsideSection(let expected, _) = error else {
                return XCTFail("expected headerOutsideSection, found \(error)")
            }
            XCTAssertEqual(expected, Int(ModuleManifest.manifestRegion))
        }
    }

    private func syntheticPiece(module index: Int, part: Int) -> ModuleManifest.Piece {
        let offset = UInt64(0x4000 + index * 0x4000 + part * 0x1000)
        return ModuleManifest.Piece(
            section: "__m\(index)p\(part)",
            offset: offset,
            length: 0x1000,
            executable: true
        )
    }

    private func syntheticModule(_ index: Int) -> ModuleManifest.Module {
        var pieces: [ModuleManifest.Piece] = []
        for part in 0..<4 { pieces.append(syntheticPiece(module: index, part: part)) }
        return ModuleManifest.Module(
            name: "m\(index)",
            buildID: mainBuildID,
            imageBase: UInt64(0x4000 + index * 0x4000),
            imageSize: 0x4000,
            textEnd: 0x3F00,
            patchOffset: 0x4000,
            pieces: pieces
        )
    }

    func testAManifestTooLargeForItsRegionIsRefused() {
        var modules: [ModuleManifest.Module] = []
        for index in 0..<30 { modules.append(syntheticModule(index)) }
        let size = ModuleManifest.encodedSize(modules: modules.count, pieces: modules.count * 4)
        XCTAssertGreaterThan(size, Int(ModuleManifest.manifestRegion))
        XCTAssertThrowsError(try ModuleManifest.write(ModuleManifest.Image(modules: modules))) { error in
            guard case ModuleManifest.Failure.manifestTooLarge = error else {
                return XCTFail("expected manifestTooLarge, found \(error)")
            }
        }
    }

    // MARK: - Names and build IDs

    func testTwoModulesOfTheSameNameAreRefusedOnWriting() {
        var duplicated = image()
        duplicated.modules[1].name = "main"
        XCTAssertThrowsError(try ModuleManifest.write(duplicated)) { error in
            XCTAssertEqual(error as? ModuleManifest.Failure, .duplicateName("main"))
        }
    }

    func testTwoModulesOfTheSameNameAreRefusedOnReading() throws {
        var encoded = try ModuleManifest.write(image())
        for index in 0..<4 { encoded[moduleField(1, 0) + index] = Array("main".utf8)[index] }
        for index in 4..<ModuleManifest.nameBytes { encoded[moduleField(1, 0) + index] = 0 }
        XCTAssertThrowsError(try ModuleManifest.read(encoded, sectionLength: sectionLength)) { error in
            XCTAssertEqual(error as? ModuleManifest.Failure, .duplicateName("main"))
        }
    }

    func testANameThatFillsItsFieldIsRefusedOnReading() throws {
        var encoded = try ModuleManifest.write(image())
        for index in 0..<ModuleManifest.nameBytes { encoded[moduleField(0, 0) + index] = UInt8(ascii: "x") }
        XCTAssertThrowsError(try ModuleManifest.read(encoded, sectionLength: sectionLength)) { error in
            XCTAssertEqual(error as? ModuleManifest.Failure, .nameTooLong(0))
        }
    }

    func testABuildIDThatIsNotHexIsRefused() {
        var bad = image()
        bad.modules[0].buildID = "zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz"
        XCTAssertThrowsError(try ModuleManifest.write(bad)) { error in
            XCTAssertEqual(error as? ModuleManifest.Failure, .buildIDNotHexadecimal("main"))
        }
    }

    func testAnAllZeroBuildIDIsRefused() {
        var zero = image()
        zero.modules[0].buildID = String(repeating: "0", count: 32)
        XCTAssertThrowsError(try ModuleManifest.write(zero)) { error in
            XCTAssertEqual(error as? ModuleManifest.Failure, .zeroBuildID("main"))
        }
    }

    func testAMissingBuildIDIsRefused() {
        var missing = image()
        missing.modules[0].buildID = ""
        XCTAssertThrowsError(try ModuleManifest.write(missing)) { error in
            XCTAssertEqual(error as? ModuleManifest.Failure, .badBuildID("main"))
        }
    }

    // MARK: - Piece records

    func testAPieceIndexPastThePiecesIsRefused() throws {
        var encoded = try ModuleManifest.write(image())
        encoded[moduleField(1, 32)] = 3
        XCTAssertThrowsError(try ModuleManifest.read(encoded, sectionLength: sectionLength)) { error in
            guard case ModuleManifest.Failure.pieceIndexOutOfRange = error else {
                return XCTFail("expected pieceIndexOutOfRange, found \(error)")
            }
        }
    }

    func testAPieceThatTwoModulesWouldShareIsRefused() throws {
        var encoded = try ModuleManifest.write(image())
        encoded[moduleField(1, 32)] = 0
        XCTAssertThrowsError(try ModuleManifest.read(encoded, sectionLength: sectionLength)) { error in
            guard case ModuleManifest.Failure.pieceRangesNotContiguous(let name, let expected, let found) = error else {
                return XCTFail("expected pieceRangesNotContiguous, found \(error)")
            }
            XCTAssertEqual(name, "sdk")
            XCTAssertEqual(expected, 2)
            XCTAssertEqual(found, 0)
        }
    }

    func testAPieceFlagThatIsNotDefinedIsRefused() throws {
        var encoded = try ModuleManifest.write(image())
        encoded[pieceField(0, 32)] = 0x80
        XCTAssertThrowsError(try ModuleManifest.read(encoded, sectionLength: sectionLength)) { error in
            guard case ModuleManifest.Failure.badPieceFlags(let module, _, let flags) = error else {
                return XCTFail("expected badPieceFlags, found \(error)")
            }
            XCTAssertEqual(module, "main")
            XCTAssertEqual(flags, 0x80)
        }
    }

    func testAPieceThatIsNotOnAnInstructionIsRefused() {
        var off = image()
        off.modules[0].pieces[1].offset += 2
        XCTAssertThrowsError(try ModuleManifest.write(off)) { error in
            XCTAssertEqual(
                error as? ModuleManifest.Failure,
                .misalignedPiece(module: "main", section: "__img", offset: 0xC002)
            )
        }
    }

    func testAPiecePastTheEndOfTheSectionIsRefused() throws {
        var past = ModuleManifest.Image(modules: [])
        past.modules.append(ModuleManifest.Module(
            name: "main",
            buildID: mainBuildID,
            imageBase: 0x4000,
            imageSize: 0x2000,
            textEnd: 0x1F00,
            patchOffset: 0x2000,
            pieces: [
                .init(section: "__dmmainx0", offset: 0x17000, length: 0x2000, executable: true)
            ]
        ))
        let encoded = try ModuleManifest.write(past)
        XCTAssertEqual(encoded.count, ModuleManifest.encodedSize(modules: 1, pieces: 1))
        XCTAssertThrowsError(try ModuleManifest.read(encoded, sectionLength: sectionLength)) { error in
            XCTAssertEqual(
                error as? ModuleManifest.Failure,
                .pieceOutsideSection(
                    module: "main", section: "__dmmainx0",
                    offset: 0x17000, length: 0x2000, sectionLength: sectionLength
                )
            )
        }
    }

    func testAnExecutablePieceWritesFlagOneAndANonExecutableZero() throws {
        let encoded = try ModuleManifest.write(image())
        XCTAssertEqual(encoded[pieceField(0, 32)], 1)
        XCTAssertEqual(encoded[pieceField(1, 32)], 0)
        XCTAssertEqual(encoded[pieceField(2, 32)], 1)
        let decoded = try ModuleManifest.read(encoded, sectionLength: sectionLength)
        XCTAssertEqual(decoded.module(named: "main")?.pieces.first?.executable, true)
        XCTAssertEqual(decoded.module(named: "main")?.pieces.last?.executable, false)
        XCTAssertEqual(decoded, image())
    }

    func testModuleImagesThatOverlapAreRefused() {
        var overlapping = image()
        overlapping.modules[1].imageBase = 0x8000
        overlapping.modules[1].pieces = [
            .init(section: "__dmsdkx0", offset: 0x8000, length: 0x4000, executable: true)
        ]
        XCTAssertThrowsError(try ModuleManifest.write(overlapping)) { error in
            guard case ModuleManifest.Failure.overlappingPieces = error else {
                return XCTFail("expected overlappingPieces, found \(error)")
            }
        }
    }

    // MARK: - Module geometry

    func testAModuleThatIsNotOnAPageIsRefused() {
        var off = image()
        off.modules[1].imageBase = 0x10100
        off.modules[1].pieces[0].offset = 0x10100
        XCTAssertThrowsError(try ModuleManifest.write(off)) { error in
            XCTAssertEqual(error as? ModuleManifest.Failure, .misalignedImage(name: "sdk", base: 0x10100))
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

    func testAnImageWhoseEndOverflowsIsRefused() {
        var overflowing = image()
        overflowing.modules[1].imageBase = 0xFFFFFFFFFFFFC000
        overflowing.modules[1].pieces[0].offset = 0xFFFFFFFFFFFFC000
        XCTAssertThrowsError(try ModuleManifest.write(overflowing)) { error in
            guard case ModuleManifest.Failure.imageOutsideSection = error else {
                return XCTFail("expected imageOutsideSection, found \(error)")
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

    // MARK: - The header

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
        XCTAssertThrowsError(try ModuleManifest.read(encoded, sectionLength: sectionLength)) { error in
            XCTAssertEqual(error as? ModuleManifest.Failure, .badVersion(9))
        }
    }

    func testAHeaderThatDoesNotMatchItsCountsIsRefused() throws {
        var encoded = try ModuleManifest.write(image())
        encoded[24] = 3
        XCTAssertThrowsError(try ModuleManifest.read(encoded, sectionLength: sectionLength)) { error in
            guard case ModuleManifest.Failure.headerSizeMismatch = error else {
                return XCTFail("expected headerSizeMismatch, found \(error)")
            }
        }
    }

    func testMoreModulesThanASectionCanHoldAreRefused() {
        let many = ModuleManifest.Image(modules: (0...ModuleManifest.maxModules).map { index in
            ModuleManifest.Module(
                name: "m\(index)",
                buildID: mainBuildID,
                imageBase: UInt64(index) * ModuleManifest.pageAlignment,
                imageSize: ModuleManifest.pageAlignment,
                textEnd: 0x3F00,
                patchOffset: 0x4000,
                pieces: [.init(
                    section: "__m\(index)",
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
}
