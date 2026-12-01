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
        XCTAssertEqual(embedded.manifest.modules[0].pieces[2].offset, 0x8004)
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
