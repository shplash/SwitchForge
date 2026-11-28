import XCTest

final class ModuleEmbeddingTests: XCTestCase {

    private let firstBuildID = "294d920907e888814f9040550861fdf5"
    private let secondBuildID = "f118ae1c2e7728471aaf1a0d58484968"
    private let sectionLength: UInt64 = 0x2000000

    private func fixups(_ buildID: String) -> String {
        "# BUILD_ID\t\(buildID)\nTEXT_END\t0x1000\nPATCH_OFF\t0x4000\n"
    }

    private func patched(_ seed: UInt8, patchAreaIsZero: Bool = false) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 0x4400)
        for index in 0..<0x1000 { bytes[index] = seed | 1 }
        for index in 0x1000..<0x4000 { bytes[index] = seed ^ 0x5A }
        if !patchAreaIsZero {
            for index in 0x4000..<0x4400 { bytes[index] = 0xC0 | seed }
        }
        return bytes
    }

    private func module(
        _ name: String, _ buildID: String, seed: UInt8, patchAreaIsZero: Bool = false
    ) throws -> EmbedPlanner.ModulePlan {
        try EmbedPlanner.plan(
            fixups: fixups(buildID),
            patched: patched(seed, patchAreaIsZero: patchAreaIsZero),
            name: name
        )
    }

    private func plan() throws -> EmbedPlanner.Plan {
        EmbedPlanner.Plan(modules: [
            try module("main", firstBuildID, seed: 0x01),
            try module("sdk", secondBuildID, seed: 0x41, patchAreaIsZero: true)
        ])
    }

    func testTheManifestSitsAtTheStartOfTheSection() throws {
        let embedded = try EmbedPlanner.embed(for: try plan())
        XCTAssertEqual(embedded.manifest.modules.count, 2)
        XCTAssertEqual(Array(embedded.payload[0..<8]), Array("DMMODIDX".utf8))
        let header = ModuleManifest.encodedSize(modules: 2, pieces: 6)
        XCTAssertEqual(
            Array(embedded.payload[header..<Int(ModuleManifest.manifestRegion)]),
            [UInt8](repeating: 0, count: Int(ModuleManifest.manifestRegion) - header)
        )
    }

    func testEveryModuleStartsOnAPageAfterTheManifestRegion() throws {
        let embedded = try EmbedPlanner.embed(for: try plan())
        XCTAssertGreaterThanOrEqual(embedded.manifest.modules[0].imageBase, ModuleManifest.manifestRegion)
        XCTAssertLessThan(
            embedded.manifest.modules[0].imageBase,
            ModuleManifest.manifestRegion + ModuleManifest.pageAlignment,
            "the first image starts on the first page after the region"
        )
        XCTAssertEqual(embedded.manifest.modules[0].imageBase % ModuleManifest.pageAlignment, 0)
        XCTAssertEqual(embedded.manifest.modules[1].imageBase % ModuleManifest.pageAlignment, 0)
        XCTAssertGreaterThanOrEqual(
            embedded.manifest.modules[1].imageBase,
            embedded.manifest.modules[0].imageBase + embedded.manifest.modules[0].imageSize
        )
        for module in embedded.manifest.modules {
            for piece in module.pieces {
                XCTAssertGreaterThanOrEqual(piece.offset, ModuleManifest.manifestRegion)
                XCTAssertEqual(piece.offset % ModuleManifest.pieceAlignment, 0)
            }
        }
    }

    func testTheIndexRoundTripsAndDescribesTheSamePayload() throws {
        let planned = try plan()
        let embedded = try EmbedPlanner.embed(for: planned)
        let decoded = try ModuleManifest.read(embedded.payload, sectionLength: sectionLength)
        XCTAssertEqual(decoded, embedded.manifest)

        for (index, module) in decoded.modules.enumerated() {
            let source = planned.modules[index]
            XCTAssertEqual(module.name, source.name)
            XCTAssertEqual(module.buildID, source.buildID)
            XCTAssertEqual(module.textEnd, source.textEnd)
            XCTAssertEqual(module.patchOffset, source.patchOffset)
            XCTAssertEqual(module.pieces.map(\.section), source.pieces.map(\.section))
            XCTAssertEqual(module.pieces.map(\.executable), source.pieces.map(\.executable))

            var expected = module.imageBase
            for (pieceIndex, piece) in module.pieces.enumerated() {
                XCTAssertEqual(piece.offset, expected)
                XCTAssertEqual(piece.length, UInt64(source.pieces[pieceIndex].bytes.count))
                expected += piece.length
                let start = Int(piece.offset)
                let stop = min(Int(piece.end), embedded.payload.count)
                guard start < stop else { continue }
                XCTAssertEqual(
                    Array(embedded.payload[start..<stop]),
                    Array(source.pieces[pieceIndex].bytes.prefix(stop - start))
                )
            }
            XCTAssertEqual(module.imageSize, expected - module.imageBase)
        }
    }

    func testThePayloadCarriesNoTrailingZeroTail() throws {
        let embedded = try EmbedPlanner.embed(for: try plan())
        XCTAssertNotEqual(embedded.payload.last, 0)
        XCTAssertGreaterThan(embedded.trimmedTail, 0)
        let laid = embedded.payload.count + embedded.trimmedTail
        for module in embedded.manifest.modules {
            XCTAssertLessThanOrEqual(Int(module.imageBase + module.imageSize), laid)
        }
    }

    func testAModuleWhosePatchAreaIsPastItsTrimmedDataIsPadded() throws {
        var planned = try plan()
        planned.modules[0].pieces[1].bytes = []
        let embedded = try EmbedPlanner.embed(for: planned)
        let module = embedded.manifest.modules[0]
        XCTAssertGreaterThanOrEqual(module.imageSize, module.patchOffset)
        XCTAssertEqual(module.imageSize, module.pieces.reduce(0) { $0 + $1.length })
        XCTAssertNoThrow(try ModuleManifest.read(embedded.payload, sectionLength: sectionLength))
    }

    func testTheIndexMatchesTheSectionItIsWrittenInto() throws {
        let planned = try plan()
        let embedded = try EmbedPlanner.embed(for: planned)
        let built = SyntheticMachO.buildWithGameSections(
            textSectionNames: ["__dmcode"],
            gameSectionSize: 0x14000
        )
        let reserved = try XCTUnwrap(
            try MachO.parse(built.bytes, fileLength: built.fileLength).section("__TEXT", "__dmcode")
        )
        XCTAssertLessThanOrEqual(UInt64(embedded.payload.count + embedded.trimmedTail), reserved.size)

        let written = try MachOWriter.write(
            embedded.payload,
            toSectionIn: "__TEXT",
            section: "__dmcode",
            of: built.bytes,
            fileLength: built.fileLength
        )
        let section = try XCTUnwrap(written.image.section("__TEXT", "__dmcode"))
        XCTAssertEqual(section.offset, reserved.offset, "the section must not move")
        XCTAssertEqual(section.size, reserved.size)

        let start = Int(section.offset)
        let inSection = Array(written.bytes[start..<(start + Int(section.size))])
        let decoded = try ModuleManifest.read(inSection, sectionLength: section.size)
        XCTAssertEqual(decoded, embedded.manifest, "the file carries the index that was built with it")

        for (index, module) in decoded.modules.enumerated() {
            let source = planned.modules[index]
            XCTAssertEqual(module.imageBase % ModuleManifest.pageAlignment, 0)
            for (pieceIndex, piece) in module.pieces.enumerated() {
                let expected = source.pieces[pieceIndex].bytes
                let low = Int(piece.offset)
                let high = min(Int(piece.end), inSection.count)
                XCTAssertLessThanOrEqual(high, inSection.count)
                XCTAssertEqual(
                    Array(inSection[low..<high].prefix(expected.count)),
                    expected,
                    "\(module.name) \(piece.section) is at the offset the index gives, counted from the section"
                )
            }
        }
    }

    func testAFailedLayoutIsNotWrittenAsAHalfIndex() throws {
        var planned = try plan()
        planned.modules[0].name = "not a name that fits"
        XCTAssertThrowsError(try EmbedPlanner.embed(for: planned))
    }
}
