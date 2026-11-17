import XCTest

final class ModuleEmbeddingTests: XCTestCase {

    private let firstBuildID = "294d920907e888814f9040550861fdf5"
    private let secondBuildID = "f118ae1c2e7728471aaf1a0d58484968"
    private let sectionLength: UInt64 = 0x2000000

    private func fixups(_ buildID: String) -> String {
        "# BUILD_ID\t\(buildID)\nTEXT_END\t0x1000\nPATCH_OFF\t0x4000\n"
    }

    private func patched(_ seed: UInt8) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 0x4400)
        for index in 0..<0x1000 { bytes[index] = seed | 1 }
        for index in 0x1000..<0x4000 { bytes[index] = seed ^ 0x5A }
        for index in 0x4000..<0x4400 { bytes[index] = 0xC0 | seed }
        return bytes
    }

    private func module(_ name: String, _ buildID: String, seed: UInt8) throws -> EmbedPlanner.ModulePlan {
        try EmbedPlanner.plan(fixups: fixups(buildID), patched: patched(seed), name: name)
    }

    private func plan() throws -> EmbedPlanner.Plan {
        EmbedPlanner.Plan(modules: [
            try module("main", firstBuildID, seed: 0x01),
            try module("sdk", secondBuildID, seed: 0x41)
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
        XCTAssertEqual(embedded.manifest.modules[0].imageBase, ModuleManifest.manifestRegion)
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

    func testAFailedLayoutIsNotWrittenAsAHalfIndex() throws {
        var planned = try plan()
        planned.modules[0].name = "not a name that fits"
        XCTAssertThrowsError(try EmbedPlanner.embed(for: planned))
    }
}
