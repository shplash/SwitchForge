import Foundation
import XCTest
#if canImport(SFX18Producer)
import SFX18Producer
#endif

final class X18ProducerTests: XCTestCase {
    static func module(_ instructions: [UInt32], bss: UInt32 = 0x7000) -> NSO.Module {
        let end: UInt32 = 0x8124
        let sizes: [UInt32] = [UInt32(12 + instructions.count * 4), 0x4000, end - 0x8000]
        let segments = NSO.segmentNames.enumerated().map { index, name in
            NSO.Segment(name: name, fileOffset: 0, memoryOffset: UInt32(index * 0x4000),
                size: sizes[index], storedSize: sizes[index], compressed: false, hashed: false)
        }
        var image = [UInt8](repeating: 0, count: Int(end))
        func word(_ at: Int, _ value: UInt32) { NSORewriter.writeU32(&image, at, value) }
        word(0, 0x1400_0002)
        word(4, 0x4000)
        for (index, instruction) in (instructions + [0xD65F_03C0]).enumerated() { word(8 + index * 4, instruction) }
        word(0x4000, 0x3044_4F4D)
        word(0x4004, 0x100)
        word(0x4008, end - 0x4000)
        word(0x400C, end + bss - 0x4000)
        word(0x4010, 0x1000)
        word(0x4014, 0x1014)
        image.replaceSubrange(0x5000..<0x5004, with: [1, 0x1B, 3, 0x3B])
        word(0x5004, 0x1FC)
        word(0x5008, 1)
        word(0x500C, UInt32(bitPattern: 8 - 0x5000))
        word(0x5010, 0x240)
        word(0x5200, 16)
        image.replaceSubrange(0x5208..<0x5211, with: [1, 0x7A, 0x52, 0, 4, 0x78, 0x1E, 1, 0x1B])
        word(0x5240, 16)
        word(0x5244, 0x44)
        word(0x5248, UInt32(bitPattern: 8 - 0x5248))
        word(0x524C, UInt32((instructions.count + 1) * 4))
        for (index, pair) in [(UInt32(6), UInt32(0x4200)), (5, 0x4218), (7, 0x4220), (8, 24), (9, 24)].enumerated() {
            word(0x4100 + index * 16, pair.0)
            word(0x4108 + index * 16, pair.1)
        }
        word(0x4220, 0x8000)
        word(0x4228, 1027)
        word(0x4230, 0x8100)
        image[0x8100] = 0xA5
        image[Int(end) - 1] = 0x5A
        return NSO.Module(header: NSO.Header(flags: 0, segments: segments, bssSize: bss,
            moduleID: Array(repeating: 0x11, count: 32)), image: image, decompressed: [], hashesVerified: [])
    }

    func testProductionEntryRewritesOrdinaryX18AndW18() throws {
        for instruction in [UInt32(0xAA00_03F2), 0x8B12_0000, 0xF940_0240, 0xF900_0012, 0x5280_0072] {
            let input = Self.module([instruction])
            let result = try NSORewriter.rewriteForNxNative(module: input)
            XCTAssertNotEqual(NSORewriter.readU32(result.patched, 8), instruction)
            XCTAssertEqual(NSORewriter.readU32(result.patched, 8) & 0xFC00_0000, 0x1400_0000)
            XCTAssertFalse(try XCTUnwrap(result.sidecars["sites.tsv"]).isEmpty)
            XCTAssertTrue(try XCTUnwrap(result.sidecars["producer.log"]).contains("5b8d815c0b4accc63c4591e141caa2b667b31421"))
            XCTAssertTrue(result.outstanding.isEmpty)
        }
    }

    func testConditionalBranchesAndAddressMaterialization() throws {
        for instruction in [UInt32(0xB400_0052), 0xB500_0052, 0x3610_0052, 0x1000_0052, 0x9000_0012] {
            let input = Self.module([instruction, 0xD503_201F])
            let result = try NSORewriter.rewriteForNxNative(module: input)
            XCTAssertNotEqual(NSORewriter.readU32(result.patched, 8), instruction)
            XCTAssertFalse(try XCTUnwrap(result.sidecars["sites.tsv"]).isEmpty)
        }
    }

    func testDirectControlFlowAndRelocationsSurviveProductionRewrite() throws {
        let input = Self.module([0xAA00_03F2, 0x9400_0002, 0x1400_0002, 0xD503_201F])
        let result = try NSORewriter.rewriteForNxNative(module: input)
        XCTAssertEqual(NSORewriter.readU32(result.patched, 12), 0x9400_0002)
        XCTAssertEqual(NSORewriter.readU32(result.patched, 16), 0x1400_0002)
        XCTAssertEqual(Array(result.patched[0x4100..<0x4238]), Array(input.image[0x4100..<0x4238]))
        XCTAssertEqual(result.patched[0x8100], 0xA5)
        XCTAssertEqual(result.patched[0x8123], 0x5A)
    }

    func testAtomicSequenceIsRewrittenAsAWindow() throws {
        let input = Self.module([0x885F_7C52, 0x8800_7C52, 0x35FF_FFC0])
        let result = try NSORewriter.rewriteForNxNative(module: input)
        XCTAssertNotEqual(Array(result.patched[8..<20]), Array(input.image[8..<20]))
        XCTAssertFalse(try XCTUnwrap(result.sidecars["sites.tsv"]).isEmpty)
    }

    func testActualProducerSPINGateIsAcceptedBySignedPlanner() throws {
        let input = Self.module([0xB940_0008, 0x35FF_FFE8])
        let result = try NSORewriter.rewriteForNxNative(module: input)
        XCTAssertTrue(result.gates.split(separator: "\n").contains { $0.contains("\tspin\t0\t") })
        let plan = try EmbedPlanner.plan(fixups: result.fixups, patched: result.patched,
                                         name: "main", gates: result.gates)
        let embedded = try EmbedPlanner.embed(for: .init(modules: [plan]))
        XCTAssertEqual(embedded.version, 3)
        XCTAssertGreaterThan(embedded.gateCount, 0)
    }

    func testProducedGatesAndImageAreAcceptedByProductionV3Reader() throws {
        let result = try NSORewriter.rewriteForNxNative(module: Self.module([0xAA00_03F2, 0xD400_0801, 0xD53B_E034]))
        let plan = try EmbedPlanner.plan(fixups: result.fixups, patched: result.patched, name: "main", gates: result.gates)
        let embedded = try EmbedPlanner.embed(for: EmbedPlanner.Plan(modules: [plan]))
        XCTAssertEqual(embedded.version, 3)
        XCTAssertEqual(embedded.gateCount, 2)
        var section = embedded.payload
        section.append(contentsOf: repeatElement(0, count: embedded.trimmedTail))
        var index = SFModuleIndexV3()
        let error = section.withUnsafeBufferPointer { sf_module_index_v3_read($0.baseAddress, $0.count, &index) }
        XCTAssertNil(error.map { String(cString: $0) })
        XCTAssertEqual(index.count, 1)
        XCTAssertEqual(index.gate_count, 2)
    }

    func testFrontPatchPreservesCompactFileAndSignedOffsets() throws {
        let result = try NSORewriter.rewriteForNxNative(module: Self.module([0xAA00_03F2, 0xD400_0801], bss: 0x1200_0000))
        XCTAssertLessThan(result.patchOffset, 0)
        XCTAssertLessThan(result.patched.count, 0x20000)
        let plan = try EmbedPlanner.plan(fixups: result.fixups, patched: result.patched, name: "main", gates: result.gates)
        XCTAssertEqual(try EmbedPlanner.embed(for: EmbedPlanner.Plan(modules: [plan])).version, 3)
    }

    func testMalformedInputAndUnknownModuleRefuseExplicitly() throws {
        var input = Self.module([0xAA00_03F2])
        input.image[0x4000] = 0
        XCTAssertThrowsError(try NSORewriter.rewriteForNxNative(module: input))
        XCTAssertThrowsError(try NSORewriter.rewriteForNxNative(module: Self.module([0xAA00_03F2]), name: "../main"))
        input = Self.module([0xAA00_03F2])
        input.header.segments[2].memoryOffset = 0
        XCTAssertThrowsError(try NSORewriter.rewriteForNxNative(module: input))
    }

    func testActualStagePublishesNativeProducerEvidenceTransactionally() throws {
        let fm = FileManager.default
        let build = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: build) }
        let exefs = build.appendingPathComponent("extract/ExeFS")
        try fm.createDirectory(at: exefs, withIntermediateDirectories: true)
        try Data().write(to: exefs.appendingPathComponent("main"))
        let summaries = try NSORewriteArtifacts.stage(in: build, isCancelled: { false }) { _ in
            Self.module([0xAA00_03F2, 0xD400_0801])
        }
        XCTAssertEqual(summaries.count, 1)
        XCTAssertEqual(summaries[0].outstandingSites, 0)
        let output = build.appendingPathComponent(NSORewriteArtifacts.directoryName)
        let log = try String(contentsOf: output.appendingPathComponent("main.producer.log"), encoding: .utf8)
        XCTAssertTrue(log.contains("serial in-process rewrite"))
        let patched = try Data(contentsOf: output.appendingPathComponent("main.patched.bin"))
        XCTAssertNotEqual(NSORewriter.readU32(Array(patched), 8), 0xAA00_03F2)
    }
}
