import XCTest
import Foundation

final class NSORewriterTests: XCTestCase {
    private static let ldxrW: UInt32 = 0x885F_7C20
    private static let ldxrX: UInt32 = 0xC85F_7C20
    private static let ldaxrW: UInt32 = 0x885F_FC20
    private static let stxrW: UInt32 = 0x8800_7C41
    private static let stlxrW: UInt32 = 0x8800_FC41
    private static let mrsTPIDR: UInt32 = 0xD53B_D040
    private static let mrsTPIDRRO: UInt32 = 0xD53B_D060
    private static let msrTPIDR: UInt32 = 0xD51B_D040
    private static let mrsCNTPCT: UInt32 = 0xD53B_E020
    private static let mrsCNTVCT: UInt32 = 0xD53B_E040
    private static let mrsCNTFRQ: UInt32 = 0xD53B_E000
    private static let mrsCTR: UInt32 = 0xD53B_0020
    private static let svc64: UInt32 = 0xD400_0801
    private static let nop: UInt32 = 0xD503_201F

    private static func module(text: [UInt32], bss: UInt32 = 0, fixtureHeader: Bool = false) -> NSO.Module {
        let rx = fixtureHeader ? 0x4000 : 0x1000
        let words = fixtureHeader ? [0x1400_0002, UInt32(rx)] + text : text
        var image = [UInt8](repeating: 0, count: 3 * rx)
        for (i, word) in words.enumerated() { NSORewriter.writeU32(&image, i * 4, word) }
        if fixtureHeader { NSORewriter.writeU32(&image, rx, 0x3044_4F4D) }
        let sizes = [words.count * 4, rx, rx]
        let segments = ["text", "rodata", "data"].enumerated().map { index, name in
            NSO.Segment(name: name, fileOffset: 0, memoryOffset: UInt32(index * rx), size: UInt32(sizes[index]),
                        storedSize: UInt32(sizes[index]), compressed: false, hashed: false)
        }
        return NSO.Module(header: NSO.Header(flags: 0, segments: segments, bssSize: bss,
                                            moduleID: Array(repeating: 0x11, count: 0x20)),
                          image: image, decompressed: [], hashesVerified: [])
    }

    static func gateFixture(bss: UInt32) throws -> NSORewriter.NxNativeResult {
        try NSORewriter.rewriteDiagnosticForNxNative(module: module(
            text: [svc64, mrsCNTPCT | 20, mrsCNTVCT | 18, nop], bss: bss, fixtureHeader: true
        ))
    }

    private func words(_ image: [UInt8], at: Int, count: Int) -> [UInt32] {
        (0..<count).map { NSORewriter.readU32(image, at + $0 * 4) }
    }

    /// Independent decoder for B imm26 (sign-extend the scaled immediate).
    private func branchTarget(_ word: UInt32, pc: Int64) -> Int64 {
        XCTAssertEqual(word >> 26, 0b000101)
        return pc + (Int64(Int32(bitPattern: word << 6) >> 6) * 4)
    }

    private func adrpTarget(_ word: UInt32, pc: Int64) -> Int64 {
        XCTAssertEqual(word & 0x9F00_001F, 0x9000_0011)
        var pages = Int64(((word >> 5) & 0x7FFFF) << 2 | ((word >> 29) & 3))
        if pages & 0x10_0000 != 0 { pages -= 0x20_0000 }
        return (pc & ~0xFFF) + (pages << 12)
    }

    private func fixupValue(_ fixups: String, field: String) throws -> Int64 {
        let prefix = "# \(field)\t0x"
        let line = try XCTUnwrap(fixups.split(separator: "\n").first { $0.hasPrefix(prefix) })
        return try XCTUnwrap(Int64(line.dropFirst(prefix.count), radix: 16))
    }

    func testOnlyAuditedKingBuildsAllowQuarantinedDiagnosticRewriting() throws {
        XCTAssertEqual(KingX18Safety.moduleBuildIDs.count, 5)
        for buildID in KingX18Safety.moduleBuildIDs {
            XCTAssertEqual(buildID.count, 32)
            XCTAssertTrue(KingX18Safety.requiresQuarantine(buildID: buildID.uppercased()))
            XCTAssertFalse(KingX18Safety.requiresQuarantine(buildID: buildID + "0"))
            var input = Self.module(text: [0xAA00_03F2], fixtureHeader: true)
            input.header.moduleID = try stride(from: 0, to: buildID.count, by: 2).map {
                try XCTUnwrap(UInt8(String(buildID.dropFirst($0).prefix(2)), radix: 16))
            } + Array(repeating: 0, count: 16)
            XCTAssertThrowsError(try NSORewriter.rewriteDiagnosticForNxNative(module: input)) {
                XCTAssertEqual($0 as? NSORewriter.Error, .ordinaryX18Instruction(8, 0xAA00_03F2))
            }
            let result = try NSORewriter.rewriteDiagnosticForNxNative(module: input, isolatedKingProbe: true)
            XCTAssertEqual(NSORewriter.readU32(result.patched, 8), 0xAA00_03F2)
            XCTAssertTrue(NSORewriteArtifacts.diagnosticLines(for: result).contains {
                $0.contains("diagnostic-only export") && $0.contains(KingX18Safety.refusal)
            })
        }
        let unknown = Self.module(text: [0xAA00_03F2], fixtureHeader: true)
        XCTAssertFalse(KingX18Safety.requiresQuarantine(buildID: unknown.header.buildID))
        XCTAssertThrowsError(try NSORewriter.rewriteDiagnosticForNxNative(module: unknown, isolatedKingProbe: true))
    }

    func testNativeRewriteRefusesOrdinaryX18BeforePublishing() throws {
        for word in [UInt32(0xAA00_03F2), 0x8B12_0000, 0xF940_0240, 0xA940_4800, 0xD61F_0240, 0x8800_7C52] {
            let input = Self.module(text: [word], fixtureHeader: true)
            XCTAssertThrowsError(try NSORewriter.rewriteDiagnosticForNxNative(module: input)) {
                XCTAssertEqual($0 as? NSORewriter.Error, .ordinaryX18Instruction(8, word))
                XCTAssertTrue($0.localizedDescription.contains("virtualization is not implemented"))
            }
        }
    }

    func testNativeRewriteFailsClosedForUnmodeledInstructions() throws {
        for word in [UInt32(0), 0xFFFF_FFFF] {
            let input = Self.module(text: [word], fixtureHeader: true)
            XCTAssertThrowsError(try NSORewriter.rewriteDiagnosticForNxNative(module: input)) {
                XCTAssertEqual($0 as? NSORewriter.Error, .unvalidatedX18Instruction(8, word))
            }
        }
    }

    func testX18ValidationDistinguishesOperandsFromImmediatesAndVectorRegisters() throws {
        for word in [UInt32(0x1400_0012), 0x5280_0250, 0x3DC0_0012, 0xAD40_4800, 0xF980_0012] {
            XCTAssertEqual(NSORewriter.ordinaryX18Use(word), false)
        }
        XCTAssertEqual(NSORewriter.ordinaryX18Use(0x3DC0_0240), true)
        XCTAssertNil(NSORewriter.ordinaryX18Use(0xFFFF_FFFF))
        var input = Self.module(text: [Self.nop], fixtureHeader: true)
        NSORewriter.writeU32(&input.image, 0x4004, 0xAA00_03F2)
        NSORewriter.writeU32(&input.image, 0x8000, 0xAA00_03F2)
        XCTAssertNoThrow(try NSORewriter.rewriteDiagnosticForNxNative(module: input))
    }

    func testNativeX18ValidationSkipsOnlyKnownTextMetadata() throws {
        var input = Self.module(text: [Self.nop] + Array(repeating: Self.nop, count: 8), fixtureHeader: true)
        NSORewriter.writeU32(&input.image, 4, 12)
        NSORewriter.writeU32(&input.image, 12, 0x3044_4F4D)
        NSORewriter.writeU32(&input.image, 16, 0xAA00_03F2)
        XCTAssertNoThrow(try NSORewriter.rewriteDiagnosticForNxNative(module: input))
        NSORewriter.writeU32(&input.image, 8, 0xAA00_03F2)
        XCTAssertThrowsError(try NSORewriter.rewriteDiagnosticForNxNative(module: input)) {
            XCTAssertEqual($0 as? NSORewriter.Error, .ordinaryX18Instruction(8, 0xAA00_03F2))
        }
    }

    func testDiagnosticOrderingAndDataIsolation() throws {
        let text = [Self.ldxrW, Self.ldxrX, Self.stxrW, Self.ldaxrW, Self.nop]
        var input = Self.module(text: text)
        NSORewriter.writeU32(&input.image, 0x1000, Self.ldxrW)
        NSORewriter.writeU32(&input.image, 0x2000, Self.svc64)
        let result = try NSORewriter.rewrite(module: input, name: "main")
        XCTAssertEqual(result.rewrites.map(\.offset), [0, 4, 8])
        XCTAssertEqual(result.rewrites.map(\.before), Array(text.prefix(3)))
        XCTAssertEqual(result.rewrites.map(\.after), [Self.ldaxrW, Self.ldxrX | 0x8000, Self.stlxrW])
        XCTAssertEqual(result.alreadyOrdered, 1)
        XCTAssertEqual(words(result.image, at: 12, count: 2), [Self.ldaxrW, Self.nop])
        XCTAssertEqual(result.image.dropFirst(0x1000), input.image.dropFirst(0x1000))
    }

    func testDiagnosticReportsFullCountAndSamplesWithoutPatching() throws {
        let text = [Self.mrsTPIDR, Self.mrsTPIDRRO, Self.msrTPIDR, Self.mrsCNTPCT,
                    Self.mrsCNTVCT, Self.mrsCNTFRQ, 0xD100_43FF, 0xD100_73FF]
            + Array(repeating: Self.svc64, count: 12)
        let input = Self.module(text: text)
        let result = try NSORewriter.rewrite(module: input, name: "main")
        XCTAssertEqual(result.image, input.image)
        XCTAssertTrue(result.rewrites.isEmpty)
        XCTAssertEqual(result.outstanding.map(\.kind), ["mrs/msr tpidr_el0", "mrs/msr tpidrro_el0",
                                                       "mrs cntpct_el0", "mrs cntvct_el0", "mrs cntfrq_el0",
                                                       "svc", "misaligned sp adjustment"])
        XCTAssertEqual(result.outstanding.map(\.count), [2, 1, 1, 1, 1, 12, 1])
        XCTAssertEqual(result.outstanding.first { $0.kind == "svc" }?.firstOffsets,
                       Array(stride(from: UInt64(32), to: 64, by: 4)))
    }

    func testNxNativeCTRUsesCortexA57ProfileAndVirtualizesX18() throws {
        for register in UInt32(0)...UInt32(30) where register != 18 {
            let result = try NSORewriter.rewriteDiagnosticForNxNative(module: Self.module(
                text: [Self.mrsCTR | register], fixtureHeader: true
            ))
            XCTAssertEqual(branchTarget(NSORewriter.readU32(result.patched, 8), pc: 8), result.patchOffset)
            let stub = words(result.patched, at: Int(result.patchFileOffset), count: 3)
            XCTAssertEqual(stub[0], 0x5298_0080 | register)
            XCTAssertEqual(stub[1], 0x72B0_8880 | register)
            XCTAssertEqual(((stub[1] >> 5 & 0xffff) << 16) | (stub[0] >> 5 & 0xffff), 0x8444_C004)
            XCTAssertEqual(branchTarget(stub[2], pc: result.patchOffset + 8), 12)
            XCTAssertTrue(result.outstanding.isEmpty)
            XCTAssertTrue(result.gates.isEmpty)
        }

        let zero = try NSORewriter.rewriteDiagnosticForNxNative(module: Self.module(
            text: [Self.mrsCTR | 31], fixtureHeader: true
        ))
        XCTAssertEqual(NSORewriter.readU32(zero.patched, 8), Self.nop)
        XCTAssertEqual(zero.patched.count, Int(zero.patchFileOffset))

        let x18 = try NSORewriter.rewriteDiagnosticForNxNative(module: Self.module(
            text: [Self.mrsCTR | 18], fixtureHeader: true
        ))
        XCTAssertEqual(branchTarget(NSORewriter.readU32(x18.patched, 8), pc: 8), x18.patchOffset)
        let stub = words(x18.patched, at: Int(x18.patchFileOffset), count: 16)
        XCTAssertEqual(stub[0], 0xD100_83FF)
        XCTAssertEqual(Array(stub[1..<4]), [0xF800_03F0, 0xF800_83F1, 0xF801_03EF])
        XCTAssertEqual(stub[4], 0xD53B_D070)
        XCTAssertEqual(stub[5] & 0x9F00_001F, 0x9000_0011)
        XCTAssertEqual(adrpTarget(stub[5], pc: x18.patchOffset + 20), try fixupValue(x18.fixups, field: "KEY_PAGE_OFF"))
        XCTAssertEqual(stub[6], 0xF940_0231)
        XCTAssertEqual(stub[7], 0x8B11_0210)
        XCTAssertEqual(stub[8], 0x5298_008F)
        XCTAssertEqual(stub[9], 0x72B0_888F)
        XCTAssertEqual(stub[10], 0xF900_020F)
        XCTAssertEqual(Array(stub[11..<15]), [0xF841_03EF, 0xF840_83F1, 0xF840_03F0, 0x9100_83FF])
        XCTAssertEqual(((stub[9] >> 5 & 0xffff) << 16) | (stub[8] >> 5 & 0xffff), 0x8444_C004)
        XCTAssertEqual(branchTarget(stub[15], pc: Int64(x18.patchOffset) + 60), 12)
        XCTAssertTrue(x18.outstanding.isEmpty)
        XCTAssertTrue(x18.gates.isEmpty)
    }

    func testNxNativeCTRRewritesBothSDKLineFieldConsumers() throws {
        let input = Self.module(text: [
            Self.mrsCTR | 9, 0x5310_4D29, 0x5280_008A, 0x1AC9_2149, 0xD65F_03C0,
            Self.mrsCTR | 9, 0x1200_0D29, 0x5280_008A, 0x1AC9_2149, 0xD65F_03C0
        ], fixtureHeader: true)
        let result = try NSORewriter.rewriteDiagnosticForNxNative(module: input)
        XCTAssertEqual(branchTarget(NSORewriter.readU32(result.patched, 8), pc: 8), result.patchOffset)
        XCTAssertEqual(branchTarget(NSORewriter.readU32(result.patched, 28), pc: 28), result.patchOffset + 12)
        XCTAssertEqual(words(result.patched, at: 12, count: 4), [0x5310_4D29, 0x5280_008A, 0x1AC9_2149, 0xD65F_03C0])
        XCTAssertEqual(words(result.patched, at: 32, count: 4), [0x1200_0D29, 0x5280_008A, 0x1AC9_2149, 0xD65F_03C0])
        let stubs = words(result.patched, at: Int(result.patchFileOffset), count: 6)
        for index in [0, 3] {
            let value = ((stubs[index + 1] >> 5 & 0xffff) << 16) | (stubs[index] >> 5 & 0xffff)
            XCTAssertEqual(value, 0x8444_C004)
            XCTAssertEqual(value & 0xf, 4)
            XCTAssertEqual((value >> 16) & 0xf, 4)
        }
        XCTAssertEqual(branchTarget(stubs[2], pc: result.patchOffset + 8), 12)
        XCTAssertEqual(branchTarget(stubs[5], pc: result.patchOffset + 20), 32)
        XCTAssertTrue(result.outstanding.isEmpty)
        XCTAssertTrue(result.gates.isEmpty)
    }

    func testNxNativeCTRSlotAddressAcrossADRPPageBoundary() throws {
        let text = Array(repeating: Self.mrsCTR | 9, count: 340) + [Self.mrsCTR | 18]
        let result = try NSORewriter.rewriteDiagnosticForNxNative(module: Self.module(text: text, fixtureHeader: true))
        let site = Int64(8 + 340 * 4)
        let stubOffset = Int(result.patchFileOffset) + 340 * 12
        XCTAssertEqual(result.patchOffset, 0x10000)
        XCTAssertEqual(result.patchOffset + Int64(340 * 12), 0x10FF0)
        XCTAssertEqual(stubOffset, 0x10FF0)
        XCTAssertEqual(branchTarget(NSORewriter.readU32(result.patched, Int(site)), pc: site), 0x10FF0)
        let stub = words(result.patched, at: stubOffset, count: 16)
        XCTAssertEqual(adrpTarget(stub[5], pc: 0x11004), try fixupValue(result.fixups, field: "KEY_PAGE_OFF"))
        XCTAssertEqual(branchTarget(stub[15], pc: 0x1102C), site + 4)
        XCTAssertTrue(result.outstanding.isEmpty)
    }

    func testNxNativeCTRBranchesBackFromFrontPatch() throws {
        let result = try NSORewriter.rewriteDiagnosticForNxNative(module: Self.module(
            text: [Self.mrsCTR | 9, Self.mrsCTR | 18], bss: 0x1200_0000, fixtureHeader: true
        ))
        XCTAssertEqual(result.patchOffset, -0x0100_0000)
        XCTAssertEqual(branchTarget(NSORewriter.readU32(result.patched, 8), pc: 8), result.patchOffset)
        XCTAssertEqual(branchTarget(NSORewriter.readU32(result.patched, 12), pc: 12), result.patchOffset + 12)
        let stubs = words(result.patched, at: Int(result.patchFileOffset), count: 19)
        XCTAssertEqual(branchTarget(stubs[2], pc: result.patchOffset + 8), 12)
        XCTAssertEqual(adrpTarget(stubs[8], pc: result.patchOffset + 32), try fixupValue(result.fixups, field: "KEY_PAGE_OFF"))
        XCTAssertEqual(branchTarget(stubs[18], pc: result.patchOffset + 72), 16)
        XCTAssertTrue(result.outstanding.isEmpty)
    }

    func testNxNativeDiagnosticsPreserveGeometryAndBoundUnhandledSamples() throws {
        let input = Self.module(text: Array(repeating: Self.mrsCNTFRQ, count: 10)
                                + [Self.mrsCTR, 0xD100_0BFF], fixtureHeader: true)
        let result = try NSORewriter.rewriteDiagnosticForNxNative(module: input)
        let lines = NSORewriteArtifacts.diagnosticLines(for: result)
        XCTAssertEqual(lines.count, 3)
        XCTAssertTrue(lines[0].contains("DATA_OFF=0x8000"))
        XCTAssertTrue(lines[0].contains("PATCH_OFF=0x10000"))
        XCTAssertTrue(lines[0].contains("PATCH_LENGTH=0x4000"))
        XCTAssertTrue(lines[1].contains("unhandled mrs cntfrq_el0: count=10"))
        XCTAssertTrue(lines[1].contains("0x8:0xd53be000"))
        XCTAssertTrue(lines[1].contains("0x24:0xd53be000"))
        XCTAssertFalse(lines[1].contains("0x28:0xd53be000"))
        let ctrWord = NSORewriter.readU32(result.patched, 0x30)
        XCTAssertEqual(branchTarget(ctrWord, pc: 0x30), result.patchOffset)
        XCTAssertEqual(NSORewriter.readU32(result.patched, Int(result.patchFileOffset)), 0x5298_0080)
        XCTAssertTrue(lines[2].contains("unhandled misaligned sp adjustment: count=1"))
        XCTAssertTrue(lines[2].contains("0x34:0xd1000bff"))
        XCTAssertTrue(result.gates.isEmpty)
    }

    func testLegacyKeyPageAlignmentAndEmptyPatch() throws {
        let sizes: [(bss: UInt32, keyPage: UInt64)] = [(0, 0x4000), (0x1000, 0x4000), (0x1001, 0x8000)]
        for (bss, keyPage) in sizes {
            let fixture = Self.module(text: [Self.nop], bss: bss)
            let result = try NSORewriter.rewrite(module: fixture, name: "main")
            XCTAssertEqual(result.keyPageOffset, keyPage)
            XCTAssertEqual(result.patchOffset, 0x1_0000)
            XCTAssertEqual(result.patched.count, Int(result.patchOffset))
            XCTAssertTrue(result.patched.dropFirst(fixture.image.count).allSatisfy { $0 == 0 })
            XCTAssertTrue(result.fixups.contains("# KEY_PAGE_OFF\t0x\(String(keyPage, radix: 16))\n"))
            XCTAssertTrue(result.fixups.contains("# BUILD_ID\t" + String(repeating: "11", count: 16) + "\n"))
            XCTAssertFalse(result.fixups.contains("KEY_KGATE_IDX"), "diagnostics must not claim the gate ABI")
        }
    }

    func testGatesUseNxNativeReturnPointAndTwoNonLinkingBranches() throws {
        let result = try Self.gateFixture(bss: 0x2001)
        XCTAssertEqual(result.patchOffset, 0x2_0000)
        XCTAssertEqual(result.patchFileOffset, 0x2_0000)
        XCTAssertEqual(result.patched.count, 0x2_4000)
        XCTAssertEqual(result.gates, "0x20020\tsvc\t64\t0x8\n0x20048\tcntpct\t20\t0xc\n0x20070\tcntvct\t18\t0x10\n")
        XCTAssertTrue(result.outstanding.isEmpty)
        for i in 0..<3 {
            let site = 8 + 4 * i, stub = 0x2_0000 + 40 * i
            XCTAssertEqual(branchTarget(NSORewriter.readU32(result.patched, site), pc: Int64(site)), Int64(stub))
            // ARM64: save FP/LR; load KGATE through key page; restore FP; BLR; LDP.
            XCTAssertEqual(words(result.patched, at: stub, count: 9), [
                0xA9BF_7BFD, 0xD53B_D07E, 0x90FF_FF9D, 0xF940_0FBD, 0x8B1D_03DE,
                0xF940_03DE, 0xF940_03FD, 0xD63F_03C0, 0xA8C1_7BFD
            ])
            XCTAssertEqual(branchTarget(NSORewriter.readU32(result.patched, stub + 36), pc: Int64(stub + 36)), Int64(site + 4))
        }
        XCTAssertTrue(result.patched.dropFirst(0x2_0000 + 120).allSatisfy { $0 == 0 })
    }

    func testLargeBSSEmitsCompactFrontPatchAndSignedGateOffsets() throws {
        let result = try Self.gateFixture(bss: 0x1200_0000)
        XCTAssertEqual(result.patchOffset, -0x100_0000)
        XCTAssertEqual(result.patchFileOffset, 0xC000)
        XCTAssertEqual(result.patched.count, 0x1_0000)
        XCTAssertTrue(result.fixups.contains("# FILE_IMAGE_LEN\t0xc000\n"))
        XCTAssertTrue(result.fixups.contains("# IMAGE_SIZE\t0x12010000\n"))
        XCTAssertTrue(result.fixups.contains("# KEY_PAGE_OFF\t0x1200c000\n"))
        XCTAssertEqual(result.gates, "-0xffffe0\tsvc\t64\t0x8\n-0xffffb8\tcntpct\t20\t0xc\n-0xffff90\tcntvct\t18\t0x10\n")
        XCTAssertEqual(branchTarget(NSORewriter.readU32(result.patched, 8), pc: 8), result.patchOffset)
        XCTAssertEqual(branchTarget(NSORewriter.readU32(result.patched, 0xC024), pc: result.patchOffset + 36), 12)
        XCTAssertEqual(NSORewriter.readU32(result.patched, 0xC008), 0x9009_807D)
    }

    func testTLSUsesKeySlotsAndNeverUsesPhysicalX18ForGuestValues() throws {
        var input = Self.module(text: [Self.mrsTPIDR | 16, Self.mrsTPIDRRO | 18, Self.msrTPIDR | 18,
                                       Self.msrTPIDR | 31, Self.mrsCNTPCT | 31, Self.mrsCNTFRQ, Self.nop],
                                fixtureHeader: true)
        // Looks like code but is inside the in-text MOD0 record; preserve every word.
        input.header.segments[0].size = 0x50
        for offset in [0x24, 0x28, 0x2C, 0x4C] {
            NSORewriter.writeU32(&input.image, offset, Self.nop)
        }
        NSORewriter.writeU32(&input.image, 4, 0x30)
        NSORewriter.writeU32(&input.image, 0x30, 0x3044_4F4D)
        NSORewriter.writeU32(&input.image, 0x38, Self.svc64)
        let result = try NSORewriter.rewriteDiagnosticForNxNative(module: input)
        XCTAssertEqual(result.gates, "")
        XCTAssertEqual(result.outstanding.map(\.kind), ["mrs cntfrq_el0"])
        XCTAssertEqual(words(result.patched, at: 0x30, count: 7), words(input.image, at: 0x30, count: 7))
        XCTAssertEqual(NSORewriter.readU32(result.patched, 4), 0x30)
        XCTAssertEqual(NSORewriter.readU32(result.patched, 0x18), Self.nop)
        let patch = Int(result.patchFileOffset)
        // Each spilling stub reserves a 32-byte frame, keeping SP aligned across helper calls.
        let firstStub = words(result.patched, at: patch, count: 9)
        XCTAssertEqual(firstStub.first, 0xD100_83FF, "sub sp, sp, #32")
        XCTAssertEqual(firstStub.last, 0x9100_83FF, "add sp, sp, #32")
        XCTAssertEqual(firstStub[2], 0xD53B_D070, "mrs x16, tpidrro_el0")
        XCTAssertEqual(firstStub[4], 0xF940_0631, "KTLS slot")
        XCTAssertEqual(firstStub[6], 0xF940_0210, "ldr x16, [x16]")
        let second = words(result.patched, at: patch + 40, count: 18)
        XCTAssertEqual(second.first, 0xD100_83FF, "sub sp, sp, #32")
        XCTAssertEqual(second.last, 0x9100_83FF, "add sp, sp, #32")
        XCTAssertEqual(second[6], 0xF940_0A31, "KTLR slot, read")
        XCTAssertEqual(second[11], 0xF940_0231, "K18 slot, write")
        XCTAssertEqual(second[8], 0xF940_020F, "ldr x15, [x16]")
        let third = words(result.patched, at: patch + 116, count: 18)
        XCTAssertEqual(third.first, 0xD100_83FF, "sub sp, sp, #32")
        XCTAssertEqual(third.last, 0x9100_83FF, "add sp, sp, #32")
        XCTAssertEqual(third[6], 0xF940_0231, "K18 slot, read")
        XCTAssertEqual(third[11], 0xF940_0631, "KTLS slot, write")
        let fourth = words(result.patched, at: patch + 192, count: 11)
        XCTAssertEqual(fourth.first, 0xD100_83FF, "sub sp, sp, #32")
        XCTAssertEqual(fourth.last, 0x9100_83FF, "add sp, sp, #32")
        XCTAssertEqual(fourth[5], 0xF940_0631, "KTLS slot")
        XCTAssertEqual(fourth[7], 0xF900_021F, "str xzr, [x16]")
        for stub in [firstStub, second, third, fourth] {
            let frameSize = (try XCTUnwrap(stub.first) >> 10) & 0xFFF
            XCTAssertEqual(frameSize, 32)
            XCTAssertEqual((try XCTUnwrap(stub.last) >> 10) & 0xFFF, frameSize)
            for word in stub where (word & 0xFFC0_0000) == 0xF800_0000 {
                XCTAssertEqual((word >> 12) & 0x100, 0, "a stub stores below SP without adjusting it")
                XCTAssertEqual((word >> 5) & 0x1F, 31, "the spill is relative to SP")
                XCTAssertLessThanOrEqual(((word >> 12) & 0x1FF) + 8, frameSize,
                                         "the spilled value stays inside the allocated frame")
            }
        }
    }

    func testRejectsUnsupportedGateRegistersAndMalformedLayouts() throws {
        for word in [Self.mrsCNTPCT | 29, Self.mrsCNTVCT | 30, 0xD51B_D060] {
            let input = Self.module(text: [word], fixtureHeader: true)
            XCTAssertThrowsError(try NSORewriter.rewriteDiagnosticForNxNative(module: input)) {
                XCTAssertEqual($0 as? NSORewriter.Error, .unsupportedSystemInstruction(8, word))
            }
        }
        var input = Self.module(text: [Self.svc64], fixtureHeader: true)
        input.header.segments.removeLast()
        XCTAssertThrowsError(try NSORewriter.rewriteDiagnosticForNxNative(module: input)) {
            XCTAssertEqual($0 as? NSORewriter.Error, .invalidLayout)
        }
        input = Self.module(text: [Self.svc64], fixtureHeader: true)
        NSORewriter.writeU32(&input.image, 4, UInt32.max)
        XCTAssertThrowsError(try NSORewriter.rewriteDiagnosticForNxNative(module: input)) {
            XCTAssertEqual($0 as? NSORewriter.Error, .invalidModuleHeader)
        }
        input = Self.module(text: [Self.svc64], bss: UInt32.max, fixtureHeader: true)
        XCTAssertThrowsError(try NSORewriter.rewriteDiagnosticForNxNative(module: input)) {
            XCTAssertEqual($0 as? NSORewriter.Error, .keyPageOutOfRange)
        }
        XCTAssertThrowsError(try NSORewriter.rewriteDiagnosticForNxNative(module: Self.module(text: [Self.svc64]))) {
            XCTAssertEqual($0 as? NSORewriter.Error, .textSharesWritablePage)
        }
    }

    func testBranchRangeAndOverflow() throws {
        let reach: Int64 = 1 << 27
        XCTAssertEqual(try NxNativeStubs.branch(from: 0, to: reach - 4), 0x15FF_FFFF)
        XCTAssertEqual(try NxNativeStubs.branch(from: 0, to: -reach), 0x1600_0000)
        XCTAssertThrowsError(try NxNativeStubs.branch(from: 0, to: reach))
        XCTAssertThrowsError(try NxNativeStubs.branch(from: 0, to: -reach - 4))
        XCTAssertThrowsError(try NxNativeStubs.branch(from: 2, to: 6))
        XCTAssertThrowsError(try NxNativeStubs.branch(from: Int64.min, to: 0))
        XCTAssertThrowsError(try NSORewriter.roundUp(UInt64.max, 0x1000))
    }

    func testRejectedPatchDoesNotEmitAnOrphanGate() throws {
        var stubs = NxNativeStubs(patchOffset: 0x2_0000, keyPage: 0x1_0000, capacity: 40)
        XCTAssertNotNil(try stubs.rewrite(0xD41F_FFE1, at: 8)) // svc #65535
        XCTAssertThrowsError(try stubs.rewrite(Self.svc64, at: 12)) {
            XCTAssertEqual($0 as? NSORewriter.Error, .patchTooLarge)
        }
        XCTAssertEqual(stubs.gateTable, "0x20020\tsvc\t65535\t0x8\n")
        XCTAssertEqual(stubs.bytes.count, 40)
    }
}
