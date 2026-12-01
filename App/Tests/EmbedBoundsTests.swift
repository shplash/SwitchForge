import XCTest

final class EmbedBoundsTests: XCTestCase {
    private let id = "0102030405060708090a0b0c0d0e0f10"

    private func fixups(_ text: String, _ patch: String) -> String {
        "# BUILD_ID\t\(id)\n# TEXT_END\t\(text)\n# PATCH_OFF\t\(patch)\n"
    }

    func testRefusesPatchOffsetsBeyondThePageRoundedFile() {
        let bytes = [UInt8](repeating: 0, count: 0x4000)
        for offset in ["0x8000", "0xffffffffffffc000"] {
            XCTAssertThrowsError(try EmbedPlanner.plan(fixups: fixups("0x1000", offset), patched: bytes, name: "main")) {
                guard case .imageLargerThanFile? = $0 as? EmbedPlanner.Failure else {
                    return XCTFail("Expected a file bound error, got \($0)")
                }
            }
        }
    }

    func testRefusesTextRoundingOverflow() {
        XCTAssertThrowsError(try EmbedPlanner.plan(fixups: fixups("0xfffffffffffffffc", "0x4000"), patched: [], name: "main")) {
            guard case .arithmeticOverflow? = $0 as? MachOWriter.Failure else {
                return XCTFail("Expected a rounding error, got \($0)")
            }
        }
    }

    func testCompactionKeepsTheLastDataWordEvenWhenItsTailIsZero() throws {
        var bytes = [UInt8](repeating: 0, count: 0xc000)
        bytes[0x4000] = 9
        bytes[0x8000] = 1
        let plan = try EmbedPlanner.plan(fixups: fixups("0x1000", "0x8000"), patched: bytes, name: "main")
        XCTAssertEqual(plan.pieces[1].bytes, [9, 0, 0, 0])
        let embedded = try EmbedPlanner.embed(for: .init(modules: [plan]))
        let pieces = embedded.manifest.modules[0].pieces
        XCTAssertEqual(pieces[1].offset, 0x8000)
        XCTAssertEqual(pieces[1].length, 0x4000)
        XCTAssertFalse(pieces[1].executable)
        XCTAssertEqual(pieces[2].offset, 0xc000)
        XCTAssertEqual(pieces[2].length, 0x4000)
        XCTAssertTrue(pieces[2].executable)
        XCTAssertEqual(embedded.payload[0x8000], 9)
        XCTAssertTrue(embedded.payload[0x8001..<0xc000].allSatisfy { $0 == 0 })
        XCTAssertEqual(embedded.payload[0xc000], 1)

        var largeGap = [UInt8](repeating: 0, count: 0x18000)
        largeGap[0x4000] = 9
        largeGap[0x14000] = 1
        let farPatch = try EmbedPlanner.plan(fixups: fixups("0x1000", "0x14000"), patched: largeGap, name: "main")
        XCTAssertThrowsError(try EmbedPlanner.embed(for: .init(modules: [farPatch]))) {
            guard case .patchOutsideStoredImage("main", 0x14000, 0xc000)? = $0 as? EmbedPlanner.Failure else {
                return XCTFail("Expected an unrepresentable v1 patch layout, got \($0)")
            }
        }
    }

    func testNamesMatchTheHostContractIncludingFullWidthSections() throws {
        let bytes = [UInt8](repeating: 0, count: 0x4000)
        let fields = fixups("0x1000", "0x4000")
        for name in ["abcdefghijk", "bad/name", "bad\u{0}name"] {
            let plan = try EmbedPlanner.plan(fixups: fields, patched: bytes, name: name)
            XCTAssertThrowsError(try EmbedPlanner.embed(for: .init(modules: [plan])))
        }
        let plan = try EmbedPlanner.plan(fixups: fields, patched: bytes, name: "abcdefghij")
        let embedded = try EmbedPlanner.embed(for: .init(modules: [plan]))
        XCTAssertEqual(embedded.manifest.modules[0].pieces[0].section, "__dmabcdefghijx0")
    }
}
