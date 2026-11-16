import XCTest
import Foundation

/// Tests for `EmbedPlanner`: how a rewritten module's bytes are cut into the pieces
/// an executable has to carry, and what the planner refuses.
///
/// Stage 9 reads the pair `NSORewriter` writes — `<name>.patched.bin` and
/// `<name>.fixups.tsv` — and decides where each part of it goes. That decision is
/// arithmetic over numbers a fixups file states, so it can be checked exactly and
/// without a device, a dump or a Mach-O. These tests check the boundaries it must not
/// cross: a patch area that is not a whole page, a text end that is not a whole
/// instruction, and a patch area that sits inside the text it is meant to follow.
///
/// What they cannot check is the other half of stage 9: whether the template's
/// reservation is big enough, whether `MachOWriter.write` accepts the payload, and
/// whether iOS loads the result. Those are `BuildPipeline.linkStage` and a device.
final class EmbedPlannerTests: XCTestCase {

    /// `loader.c` maps every piece with `vm_remap`, which takes whole 16 KB pages.
    private static let page = 0x4000

    // MARK: - Reading a fixups file

    func testTheFieldsAreReadFromTheShapeNSORewriterWrites() {
        let fields = EmbedPlanner.parseFixups(
            Self.fixups(textEnd: 0x1234, patchOffset: 0x8000, buildID: "abc123")
        )

        XCTAssertEqual(fields["TEXT_END"], "0x1234")
        XCTAssertEqual(fields["PATCH_OFF"], "0x8000")
        XCTAssertEqual(fields["BUILD_ID"], "abc123")
        XCTAssertEqual(fields.count, 7, "each line of the file is one field")
    }

    // MARK: - Where the pieces go

    func testThePiecesHoldTheWholeRewriteWithTheTextAndPatchAreasApart() throws {
        let patched = Self.counted(0x8000)
        let plan = try EmbedPlanner.plan(
            fixups: Self.fixups(textEnd: 0x1000, patchOffset: 0x4000),
            patched: patched,
            name: "main"
        )

        XCTAssertEqual(plan.sectionList, ["__TEXT,__dmmainx0", "__DMmainW,__img", "__TEXT,__dmmainx1"])
        XCTAssertEqual(
            plan.pieces.map { $0.executable }, [true, false, true],
            "the module's code runs and its writable image does not"
        )
        XCTAssertEqual(plan.pieces.map { $0.bytes.count }, [0x4000, 0, 0x4000])
        XCTAssertEqual(
            plan.pieces.reduce([UInt8]()) { $0 + $1.bytes }, patched,
            "the pieces put together are the file the rewriter wrote, byte for byte"
        )
        XCTAssertEqual(plan.reservedBytes, UInt64(patched.count))
    }

    func testATextPieceIsPaddedToTheWholePageTheHostMaps() throws {
        // A text segment shorter than a page: the piece still has to be one page, and
        // the bytes past the file's end have to be zeros rather than nothing.
        let patched = Self.counted(0x1000)
        let plan = try EmbedPlanner.plan(
            fixups: Self.fixups(textEnd: 0x1000, patchOffset: 0x4000),
            patched: patched,
            name: "main"
        )

        XCTAssertEqual(plan.pieces[0].bytes.count, 0x4000)
        XCTAssertEqual(Array(plan.pieces[0].bytes.prefix(0x1000)), patched)
        XCTAssertEqual(
            Array(plan.pieces[0].bytes[0x1000...]),
            [UInt8](repeating: 0, count: 0x3000),
            "the padding past the file's end is zeros"
        )
    }

    func testThePiecesAreGroupedIntoOneSegmentPerName() throws {
        let plan = try EmbedPlanner.plan(
            fixups: Self.fixups(textEnd: 0x1000, patchOffset: 0x4000),
            patched: Self.counted(0x8000),
            name: "main"
        )
        let segments = EmbedPlanner.plans(for: EmbedPlanner.Plan(modules: [plan]))

        XCTAssertEqual(segments.map { $0.name }, ["__TEXT", "__DMmainW"])
        XCTAssertEqual(segments[0].sections.map { $0.name }, ["__dmmainx0", "__dmmainx1"])
        XCTAssertEqual(segments[0].initialProtection & 0x4, 0x4, "__TEXT has to be executable")
        XCTAssertEqual(segments[1].initialProtection & 0x4, 0, "the writable image must not execute")
    }

    // MARK: - What it refuses

    func testAPatchAreaThatIsNotAWholePageIsRefused() {
        // 0x5000 is not a multiple of 16 KB, so no page count of it exists.
        XCTAssertThrowsError(
            try EmbedPlanner.plan(
                fixups: Self.fixups(textEnd: 0x40, patchOffset: 0x5000),
                patched: Self.counted(0x5000),
                name: "main"
            )
        ) { error in
            guard case .patchAreaNotAligned(let name, let offset)? = error as? EmbedPlanner.Failure else {
                return XCTFail("expected patchAreaNotAligned, got \(error)")
            }
            XCTAssertEqual(name, "main")
            XCTAssertEqual(offset, 0x5000)
        }
    }

    func testATextEndThatIsNotAWholeInstructionIsRefused() {
        XCTAssertThrowsError(
            try EmbedPlanner.plan(
                fixups: Self.fixups(textEnd: 0x1002, patchOffset: 0x4000),
                patched: Self.counted(0x4000),
                name: "rtld"
            )
        ) { error in
            guard case .textEndNotAligned(let name, let end)? = error as? EmbedPlanner.Failure else {
                return XCTFail("expected textEndNotAligned, got \(error)")
            }
            XCTAssertEqual(name, "rtld")
            XCTAssertEqual(end, 0x1002)
        }
    }

    func testAPatchAreaInsideTheTextItFollowsIsRefused() {
        // The text rounds up to 0x8000, and the patch area claims to start at 0x4000.
        XCTAssertThrowsError(
            try EmbedPlanner.plan(
                fixups: Self.fixups(textEnd: 0x8000, patchOffset: 0x4000),
                patched: Self.counted(0x8000),
                name: "main"
            )
        ) { error in
            guard case .patchAreaBeforeText(let name, let patch, let text)? = error as? EmbedPlanner.Failure else {
                return XCTFail("expected patchAreaBeforeText, got \(error)")
            }
            XCTAssertEqual(name, "main")
            XCTAssertEqual(patch, 0x4000)
            XCTAssertEqual(text, 0x8000)
        }
    }

    func testAFieldTheFixupsFileDoesNotHaveIsRefusedByName() {
        let fixups = Self.fixups(textEnd: 0x1000, patchOffset: 0x4000)
            .replacingOccurrences(of: "# PATCH_OFF\t0x4000", with: "")

        XCTAssertThrowsError(
            try EmbedPlanner.plan(fixups: fixups, patched: Self.counted(0x4000), name: "main")
        ) { error in
            guard case .missingField(let name, let field)? = error as? EmbedPlanner.Failure else {
                return XCTFail("expected missingField, got \(error)")
            }
            XCTAssertEqual(name, "main")
            XCTAssertEqual(field, "PATCH_OFF")
        }
    }

    func testAValueThatIsNotHexadecimalIsRefused() {
        let fixups = Self.fixups(textEnd: 0x1000, patchOffset: 0x4000)
            .replacingOccurrences(of: "# PATCH_OFF\t0x4000", with: "# PATCH_OFF\tzz")

        XCTAssertThrowsError(
            try EmbedPlanner.plan(fixups: fixups, patched: Self.counted(0x4000), name: "main")
        ) { error in
            guard case .badValue(let name, let field, let value)? = error as? EmbedPlanner.Failure else {
                return XCTFail("expected badValue, got \(error)")
            }
            XCTAssertEqual(name, "main")
            XCTAssertEqual(field, "PATCH_OFF")
            XCTAssertEqual(value, "zz")
        }
    }

    // MARK: - Reading the folder the rewrite stage published

    func testAFolderWithoutAFixupsFileIsRefusedByName() throws {
        let folder = try Self.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data(Self.counted(0x4000)).write(to: folder.appendingPathComponent("main.patched.bin"))

        XCTAssertThrowsError(try EmbedPlanner.read(folder: folder, modules: ["main"])) { error in
            guard case .noFixups(let name)? = error as? EmbedPlanner.Failure else {
                return XCTFail("expected noFixups, got \(error)")
            }
            XCTAssertEqual(name, "main")
        }
    }

    func testAFolderIsPlannedIntoOneModulePerNameAsked() throws {
        let folder = try Self.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        for name in ["main", "rtld"] {
            try Data(Self.fixups(textEnd: 0x1000, patchOffset: 0x4000, buildID: "\(name)-id").utf8)
                .write(to: folder.appendingPathComponent("\(name).fixups.tsv"))
            try Data(Self.counted(0x4000)).write(to: folder.appendingPathComponent("\(name).patched.bin"))
        }

        let plan = try EmbedPlanner.read(folder: folder, modules: ["main", "rtld"])

        XCTAssertEqual(plan.modules.map { $0.name }, ["main", "rtld"])
        XCTAssertEqual(plan.buildIDs, ["main": "main-id", "rtld": "rtld-id"])
        XCTAssertEqual(plan.reservedBytes, 2 * UInt64(Self.page))
        XCTAssertEqual(plan.sectionList.count, 6, "three pieces per module")
    }

    // MARK: - Fixtures

    /// A fixups file in the shape `NSORewriter.fixupsText` writes and `gen_embed.py`
    /// reads: `# ` then a key and a hexadecimal value, tab separated.
    private static func fixups(
        textEnd: UInt64,
        patchOffset: UInt64,
        buildID: String = "0123456789abcdef"
    ) -> String {
        var lines = [
            "# PATCH_OFF\t0x\(String(patchOffset, radix: 16))",
            "# KEY_PAGE_OFF\t0x4000",
            "# KEY_PAGE_SIZE\t0x4000",
            "# TEXT_END\t0x\(String(textEnd, radix: 16))",
            "# RO_OFF\t0x0",
            "# DATA_OFF\t0x0",
            "# BUILD_ID\t\(buildID)"
        ]
        lines.append("")
        return lines.joined(separator: "\n")
    }

    /// Bytes that all differ, so a piece cut at the wrong place shows up as a mismatch
    /// instead of matching a page of zeros.
    private static func counted(_ count: Int) -> [UInt8] {
        (0..<count).map { UInt8(truncatingIfNeeded: $0) }
    }

    private static func makeTemporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("EmbedPlannerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
}
