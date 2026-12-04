import XCTest

final class KingCTRStubTests: XCTestCase {
    private let prefix: [UInt32] = [0xD53B_0029, 0x5310_4D29, 0x5280_008A, 0x1AC9_2149]

    private func word(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        (0..<4).reduce(0) { $0 | UInt32(bytes[offset + $1]) << ($1 * 8) }
    }

    private func target(_ word: UInt32, pc: Int64) -> Int64 {
        var displacement = Int64(word & 0x03ff_ffff)
        if displacement & 0x0200_0000 != 0 { displacement -= 0x0400_0000 }
        return pc + displacement * 4
    }

    func testCTRProbeCopiesOnlyLineSizeArithmeticAndUsesGeneratedGate() throws {
        var stubs = NxNativeStubs(patchOffset: 0x200000, keyPage: 0x1fc000, capacity: 0x4000)
        try stubs.appendKingCTRProbe(words: prefix, at: 0x13bb64)
        XCTAssertEqual(stubs.bytes.count, 72)
        XCTAssertEqual(stubs.gateTable, "0x200040\tctr\t9\t0x13bb64\n")
        XCTAssertEqual(target(word(stubs.bytes, 4), pc: 0x200004), 0x200020)
        XCTAssertEqual(stride(from: 8, through: 16, by: 4).map { word(stubs.bytes, $0) }, Array(prefix.dropFirst()))
        XCTAssertEqual(word(stubs.bytes, 20), 0x2A09_03E0)
        XCTAssertEqual(word(stubs.bytes, 28), 0xD65F_03C0)
        XCTAssertEqual(word(stubs.bytes, 60), 0xD63F_03C0)
        XCTAssertEqual(target(word(stubs.bytes, 68), pc: 0x200044), 0x200008)
        XCTAssertEqual(4 << ((UInt32(0x8444C004) >> 16) & 15), 64)
        XCTAssertFalse(stubs.bytes.enumerated().contains { index, _ in
            index % 4 == 0 && word(stubs.bytes, index) & 0xffff_f000 == 0xd50b_7000
        })
    }

    func testOnlyInspectedSDKBuildEmitsProbeThroughNativeRewritePipeline() throws {
        let span = 0x140000
        let textEnd = 0x13bb74
        var image = [UInt8](repeating: 0, count: 3 * span)
        for offset in stride(from: 0, to: textEnd, by: 4) {
            NSORewriter.writeU32(&image, offset, 0xD503_201F)
        }
        NSORewriter.writeU32(&image, 0, 0x1400_0040)
        NSORewriter.writeU32(&image, 4, UInt32(span))
        NSORewriter.writeU32(&image, span, 0x3044_4F4D)
        for (index, value) in [0x100, 2 * span, 2 * span, 0x800, 0x814].enumerated() {
            NSORewriter.writeU32(&image, span + 4 + index * 4, UInt32(value))
        }
        image.replaceSubrange((span + 0x800)..<(span + 0x804), with: [1, 0x1B, 3, 0x3B])
        NSORewriter.writeU32(&image, span + 0x804, 0x1FC)
        NSORewriter.writeU32(&image, span + 0x808, 1)
        NSORewriter.writeU32(&image, span + 0x80C, UInt32(truncatingIfNeeded: 0x13BB64 - span - 0x800))
        NSORewriter.writeU32(&image, span + 0x810, 0x240)
        NSORewriter.writeU32(&image, span + 0xA00, 16)
        image.replaceSubrange((span + 0xA08)..<(span + 0xA11), with: [1, 0x7A, 0x52, 0, 4, 0x78, 0x1E, 1, 0x1B])
        NSORewriter.writeU32(&image, span + 0xA40, 16)
        NSORewriter.writeU32(&image, span + 0xA44, 0x44)
        NSORewriter.writeU32(&image, span + 0xA48, UInt32(truncatingIfNeeded: 0x13BB64 - span - 0xA48))
        NSORewriter.writeU32(&image, span + 0xA4C, 16)
        for (index, instruction) in prefix.enumerated() {
            NSORewriter.writeU32(&image, 0x13bb64 + index * 4, instruction)
        }
        let sizes = [textEnd, span, span]
        let segments = ["text", "rodata", "data"].enumerated().map { index, name in
            NSO.Segment(name: name, fileOffset: 0, memoryOffset: UInt32(index * span),
                        size: UInt32(sizes[index]), storedSize: UInt32(sizes[index]),
                        compressed: false, hashed: false)
        }
        let id: [UInt8] = [0x00, 0x23, 0xa1, 0xb0, 0x61, 0x30, 0xcd, 0x79,
                           0x5f, 0x7b, 0xc4, 0x61, 0x37, 0x72, 0xaf, 0x0a]
        var module = NSO.Module(header: NSO.Header(flags: 0, segments: segments, bssSize: 0,
                                                   moduleID: id + [UInt8](repeating: 0, count: 16)),
                                image: image, decompressed: [], hashesVerified: [])
        let result = try NSORewriter.rewriteForNxNative(module: module)
        let gates = try EmbedPlanner.parseGates(result.gates, name: "sdk",
            patchOffset: UInt64(result.patchOffset),
            patchLength: UInt64(result.patched.count) - result.patchFileOffset,
            textEnd: UInt64(textEnd))
        XCTAssertEqual(gates.count, 1)
        XCTAssertEqual(gates.first?.kind, 4)
        XCTAssertEqual(gates.first?.argument, 9)
        XCTAssertEqual(gates.first?.origOffset, 0x13bb64)
        NSORewriter.writeU32(&module.image, 0x13bb70, prefix[3] ^ 1)
        XCTAssertThrowsError(try NSORewriter.rewriteForNxNative(module: module))
        module.image = image
        module.header.moduleID[0] = 1
        XCTAssertTrue(try NSORewriter.rewriteForNxNative(module: module).gates.isEmpty)
    }

    func testProbeDescriptorCannotBeAppliedToAnotherModuleOrRegister() throws {
        let line = "0x200040\tctr\t9\t0x13bb64\n"
        XCTAssertNoThrow(try EmbedPlanner.parseGates(line, name: "sdk", patchOffset: 0x200000,
                                                   patchLength: 0x4000, textEnd: 0x140000))
        for invalid in [line.replacingOccurrences(of: "ctr\t9", with: "ctr\t8"),
                        line.replacingOccurrences(of: "0x13bb64", with: "0x13bb68"),
                        line.replacingOccurrences(of: "0x200040", with: "0x200020")] {
            XCTAssertThrowsError(try EmbedPlanner.parseGates(invalid, name: "sdk", patchOffset: 0x200000,
                                                            patchLength: 0x4000, textEnd: 0x140000))
        }
        XCTAssertThrowsError(try EmbedPlanner.parseGates(line, name: "main", patchOffset: 0x200000,
                                                        patchLength: 0x4000, textEnd: 0x140000))
    }

    func testCTRProbeRejectsChangedPrefixAndInsufficientReservation() throws {
        var stubs = NxNativeStubs(patchOffset: 0x200000, keyPage: 0x1fc000, capacity: 71)
        XCTAssertThrowsError(try stubs.appendKingCTRProbe(words: prefix, at: 0x13bb64))
        XCTAssertTrue(stubs.bytes.isEmpty)
        XCTAssertTrue(stubs.gateTable.isEmpty)
        var changed = prefix
        changed[3] ^= 1
        XCTAssertThrowsError(try stubs.appendKingCTRProbe(words: changed, at: 0x13bb64))
        XCTAssertTrue(stubs.bytes.isEmpty)
    }
}
