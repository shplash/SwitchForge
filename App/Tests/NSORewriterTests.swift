import XCTest
import Foundation

/// Tests for the module rewriter.
///
/// **The instruction words here are the point.** Every encoding this rewriter recognises
/// is asserted against the word an assembler produces for that instruction, so a mask
/// that is one bit wrong fails here rather than on a phone. The words are written out in
/// full and named, because a mask nobody can check is a mask that will be wrong.
final class NSORewriterTests: XCTestCase {

    // MARK: - The words, as an assembler emits them

    /// `ldxr w0, [x1]`. `size 001000 0 1 0 11111 0 11111 Rn Rt`.
    private static let ldxrW: UInt32 = 0x885F_7C20
    /// `ldxr x0, [x1]`, the same with the size bit (30) set.
    private static let ldxrX: UInt32 = 0xC85F_7C20
    /// `ldaxr w0, [x1]`: `ldxr` with `o1` (bit 15) set.
    private static let ldaxrW: UInt32 = 0x885F_FC20
    /// `stxr w0, w1, [x2]`: status `w0`, value `w1`, address `x2`.
    private static let stxrW: UInt32 = 0x8800_7C41
    /// `stlxr w0, w1, [x2]`: `stxr` with `o1` set.
    private static let stlxrW: UInt32 = 0x8800_FC41

    /// `mrs x0, tpidr_el0` — `S3_3_C13_C0_2`.
    private static let mrsTPIDR: UInt32 = 0xD53B_D040
    /// `mrs x0, tpidrro_el0` — `S3_3_C13_C0_3`, Horizon's `ThreadLocalRegion`.
    private static let mrsTPIDRRO: UInt32 = 0xD53B_D060
    /// `msr tpidr_el0, x0`.
    private static let msrTPIDR: UInt32 = 0xD51B_D040
    /// `mrs x0, cntpct_el0` — `S3_3_C14_C0_0`.
    private static let mrsCNTPCT: UInt32 = 0xD53B_E000
    /// `svc #0`.
    private static let svc0: UInt32 = 0xD400_0001
    /// `svc #0x40`, the same with a different immediate.
    private static let svc64: UInt32 = 0xD400_0801
    /// `sub sp, sp, #0x10`, which is already what Apple's kernel wants.
    private static let subSPAligned: UInt32 = 0xD100_43FF
    /// `sub sp, sp, #0x1C`, which is not.
    private static let subSPMisaligned: UInt32 = 0xD100_73FF
    /// `nop`, which is not any of the above.
    private static let nop: UInt32 = 0xD503_201F

    // MARK: - The masks

    /// Each mask is checked against the words above, in both directions: the word it is
    /// meant to match must match, and a word it must not match must not.
    func testTheLoadExclusiveMaskMatchesBothWidthsAndBothOrderings() {
        for word in [Self.ldxrW, Self.ldxrX, Self.ldaxrW] {
            XCTAssertEqual(
                word & NSORewriter.loadExclusiveMask, NSORewriter.loadExclusiveValue,
                "0x\(String(word, radix: 16)) must be recognised as a load-exclusive"
            )
        }
        for word in [Self.stxrW, Self.stlxrW, Self.mrsTPIDR, Self.nop, Self.svc0] {
            XCTAssertNotEqual(
                word & NSORewriter.loadExclusiveMask, NSORewriter.loadExclusiveValue,
                "0x\(String(word, radix: 16)) must not be recognised as a load-exclusive"
            )
        }
    }

    func testTheStoreExclusiveMaskMatchesBothOrderings() {
        for word in [Self.stxrW, Self.stlxrW] {
            XCTAssertEqual(
                word & NSORewriter.storeExclusiveMask, NSORewriter.storeExclusiveValue,
                "0x\(String(word, radix: 16)) must be recognised as a store-exclusive"
            )
        }
        for word in [Self.ldxrW, Self.ldaxrW, Self.nop, Self.subSPAligned] {
            XCTAssertNotEqual(
                word & NSORewriter.storeExclusiveMask, NSORewriter.storeExclusiveValue,
                "0x\(String(word, radix: 16)) must not be recognised as a store-exclusive"
            )
        }
    }

    /// `o1` is the only bit that separates `ldxr` from `ldaxr`, and the same bit
    /// separates `stxr` from `stlxr`. Setting it is the whole rewrite.
    func testTheOrderingBitIsTheOnlyDifferenceBetweenTheTwoForms() {
        XCTAssertEqual(Self.ldxrW | NSORewriter.orderingBit, Self.ldaxrW)
        XCTAssertEqual(Self.stxrW | NSORewriter.orderingBit, Self.stlxrW)
        XCTAssertEqual(Self.ldaxrW & NSORewriter.orderingBit, NSORewriter.orderingBit)
        XCTAssertEqual(Self.ldxrW & NSORewriter.orderingBit, 0)
    }

    func testTheSystemRegisterMasksRecogniseTheFourForms() {
        let cases: [(word: UInt32, value: UInt32)] = [
            (Self.mrsTPIDR, NSORewriter.mrsThreadPointer),
            (Self.mrsTPIDRRO, NSORewriter.mrsThreadLocalRegion),
            (Self.msrTPIDR, NSORewriter.msrThreadPointer),
            (Self.mrsCNTPCT, NSORewriter.mrsCounter)
        ]
        for entry in cases {
            XCTAssertEqual(
                entry.word & NSORewriter.systemRegisterMask, entry.value,
                "0x\(String(entry.word, radix: 16)) must be recognised"
            )
        }
        // The register field is the low five bits, so another destination is the same
        // instruction and must still be recognised.
        XCTAssertEqual(
            (Self.mrsTPIDR | 7) & NSORewriter.systemRegisterMask, NSORewriter.mrsThreadPointer,
            "mrs x7, tpidr_el0 is the same read into a different register"
        )
        // `mrs x0, tpidr_el1` is a different register and must not match.
        XCTAssertNotEqual(
            0xD53B_D020 & NSORewriter.systemRegisterMask, NSORewriter.mrsThreadPointer
        )
    }

    func testTheSupervisorCallMaskIgnoresTheImmediate() {
        for word in [Self.svc0, Self.svc64] {
            XCTAssertEqual(
                word & NSORewriter.supervisorCallMask, NSORewriter.supervisorCallValue,
                "0x\(String(word, radix: 16)) must be recognised as svc"
            )
        }
        for word in [Self.nop, Self.mrsTPIDR, Self.ldxrW] {
            XCTAssertNotEqual(word & NSORewriter.supervisorCallMask, NSORewriter.supervisorCallValue)
        }
    }

    func testTheStackAdjustmentMaskRecognisesSubAndAddWithSP() {
        XCTAssertEqual(Self.subSPAligned & NSORewriter.stackAdjustMask, NSORewriter.stackSubtractValue)
        XCTAssertEqual(Self.subSPMisaligned & NSORewriter.stackAdjustMask, NSORewriter.stackSubtractValue)
        XCTAssertEqual(0x9100_43FF & NSORewriter.stackAdjustMask, NSORewriter.stackAddValue)
        // The same subtract with a different destination register is not an SP adjustment.
        XCTAssertNotEqual(0xD100_43E0 & NSORewriter.stackAdjustMask, NSORewriter.stackSubtractValue)
    }

    // MARK: - The walk

    /// A module whose text is the given words, with rodata and data one page each.
    private func module(text: [UInt32], bss: UInt32 = 0) -> NSO.Module {
        var bytes: [UInt8] = []
        for word in text {
            bytes.append(UInt8(truncatingIfNeeded: word))
            bytes.append(UInt8(truncatingIfNeeded: word >> 8))
            bytes.append(UInt8(truncatingIfNeeded: word >> 16))
            bytes.append(UInt8(truncatingIfNeeded: word >> 24))
        }
        let textSize = UInt32(bytes.count)
        bytes.append(contentsOf: repeatElement(0, count: 0x1000 - bytes.count))
        bytes.append(contentsOf: [UInt8](repeating: 0xAA, count: 0x1000))   // rodata
        bytes.append(contentsOf: [UInt8](repeating: 0xBB, count: 0x1000))   // data

        let segments = [
            NSO.Segment(name: "text", fileOffset: 0x100, memoryOffset: 0,
                        size: textSize, storedSize: textSize, compressed: false, hashed: false),
            NSO.Segment(name: "rodata", fileOffset: 0x100 + textSize, memoryOffset: 0x1000,
                        size: 0x1000, storedSize: 0x1000, compressed: false, hashed: false),
            NSO.Segment(name: "data", fileOffset: 0x1100 + textSize, memoryOffset: 0x2000,
                        size: 0x1000, storedSize: 0x1000, compressed: false, hashed: false)
        ]
        let header = NSO.Header(
            flags: 0,
            segments: segments,
            bssSize: bss,
            moduleID: Array(repeating: 0x11, count: 0x20)
        )
        return NSO.Module(header: header, image: bytes, decompressed: [], hashesVerified: [])
    }

    func testAnExclusiveAccessGainsOrderingAndNothingElseChanges() throws {
        let text = [Self.ldxrW, Self.ldxrX, Self.stxrW, Self.nop]
        let result = try NSORewriter.rewrite(module: module(text: text), name: "main")

        XCTAssertEqual(result.rewrites.count, 3)
        XCTAssertEqual(result.rewrites.map { $0.after }, [Self.ldaxrW, Self.ldxrX | 0x8000, Self.stlxrW])
        XCTAssertEqual(result.rewrites.map { $0.offset }, [0, 4, 8])
        XCTAssertEqual(result.rewrites.map { $0.before }, [Self.ldxrW, Self.ldxrX, Self.stxrW])

        // The word after them is untouched, and the image is the same length as it was:
        // this rewrite changes a bit, never a size.
        XCTAssertEqual(NSORewriter.readU32(result.image, 12), Self.nop)
        XCTAssertEqual(result.image.count, module(text: text).image.count)
    }

    /// A word that already carries ordering is left exactly as it is and counted
    /// separately, so the note cannot claim a change that did not happen.
    func testAnAccessThatAlreadyHasOrderingIsLeftAlone() throws {
        let result = try NSORewriter.rewrite(module: module(text: [Self.ldaxrW]), name: "main")
        XCTAssertTrue(result.rewrites.isEmpty)
        XCTAssertEqual(result.alreadyOrdered, 1)
        XCTAssertEqual(NSORewriter.readU32(result.image, 0), Self.ldaxrW)
    }

    /// The classes that need a host are counted with their offsets, and **not** changed:
    /// redirecting a thread pointer needs a stub and a host to answer it, and writing a
    /// stub for a host that does not exist would be an invented interface.
    func testTheSitesThatNeedAHostAreCountedAndNotChanged() throws {
        let text = [Self.mrsTPIDR, Self.mrsTPIDRRO, Self.msrTPIDR, Self.mrsCNTPCT, Self.svc0, Self.svc64]
        let result = try NSORewriter.rewrite(module: module(text: text), name: "main")

        XCTAssertTrue(result.rewrites.isEmpty, "none of these can be fixed in one instruction")
        XCTAssertEqual(result.outstanding.map { $0.kind }, [
            "mrs/msr tpidr_el0",
            "mrs/msr tpidrro_el0",
            "mrs cntpct_el0",
            "svc"
        ])
        XCTAssertEqual(result.outstanding.map { $0.count }, [2, 1, 1, 2])

        // Every one of them is still the word it was.
        for (index, word) in text.enumerated() {
            XCTAssertEqual(NSORewriter.readU32(result.image, index * 4), word)
        }
    }

    /// Only the text is walked. rodata and data are bytes, and a word in them that
    /// happens to look like an opcode must not be rewritten.
    func testOnlyTheTextSegmentIsWalked() throws {
        let fixture = module(text: [Self.nop])
        // A load-exclusive word planted in the data segment.
        var image = fixture.image
        let dataOffset = Int(fixture.header.segments[2].memoryOffset)
        NSORewriter.writeU32(&image, dataOffset, Self.ldxrW)
        let planted = NSO.Module(
            header: fixture.header, image: image, decompressed: [], hashesVerified: []
        )

        let result = try NSORewriter.rewrite(module: planted, name: "main")
        XCTAssertTrue(result.rewrites.isEmpty, "the data segment is not code")
        XCTAssertEqual(NSORewriter.readU32(result.image, dataOffset), Self.ldxrW)
    }

    // MARK: - The files

    func testThePatchedFileIsTheImageThenBSSThenTheKeyPageThenThePatchArea() throws {
        let fixture = module(text: [Self.nop], bss: 0x2000)
        let result = try NSORewriter.rewrite(module: fixture, name: "main")

        let imageEnd = UInt64(fixture.image.count)
        XCTAssertEqual(result.textEnd, 4)
        XCTAssertEqual(result.keyPageOffset, 0x8000)
        XCTAssertEqual(result.patchOffset, try NSORewriter.roundUp(result.keyPageOffset + 0x4000, 0x1_0000))
        XCTAssertEqual(UInt64(result.patched.count), result.patchOffset)

        // The image's own bytes are where they were, and the bss is zeros.
        XCTAssertEqual(Array(result.patched[0..<Int(imageEnd)]), fixture.image)
        for byte in result.patched[Int(imageEnd)..<Int(result.keyPageOffset)] {
            XCTAssertEqual(byte, 0, "the bss is zero-filled")
        }
        // The key page and the padding to the patch area are zeros too, and the patch
        // area is empty because nothing needed a stub.
        for byte in result.patched[Int(result.keyPageOffset)...] {
            XCTAssertEqual(byte, 0)
        }
    }

    func testTheKeyPageStartsOnTheFirst16KBPageAfterBSS() throws {
        let cases: [(bssSize: UInt32, keyPageOffset: UInt64)] = [
            (0, 0x4000), (0x1000, 0x4000), (0x1001, 0x8000)
        ]
        for entry in cases {
            let fixture = module(text: [Self.nop], bss: entry.bssSize)
            XCTAssertEqual(fixture.image.count, 0x3000)
            let result = try NSORewriter.rewrite(module: fixture, name: "main")
            XCTAssertEqual(result.keyPageOffset, entry.keyPageOffset)
            XCTAssertTrue(result.fixups.contains("# KEY_PAGE_OFF\t0x\(String(entry.keyPageOffset, radix: 16))\n"))
        }
    }

    /// `gen_embed.py` parses this file with `dict(l[2:].split() for l in open(...))`, so
    /// every line must be `# ` then a key and a hex value, and the keys must be the ones
    /// it asks for.
    func testTheFixupsFileHasTheKeysGenEmbedReads() throws {
        let result = try NSORewriter.rewrite(module: module(text: [Self.nop], bss: 0x1000), name: "main")

        var parsed: [String: String] = [:]
        for line in result.fixups.split(separator: "\n") {
            let text = String(line)
            guard text.hasPrefix("# ") else { continue }
            // Split on **any** whitespace, because that is what the reader does:
            // `gen_embed.py` parses this with `dict(l[2:].split() ...)`, and Python's
            // bare `.split()` breaks on a run of spaces or tabs alike. This test used
            // to split on a space alone, while `fixupsText` writes a tab — so every
            // line came back as one field, the assertion below failed, and the next
            // line indexed past the end of a one-element array and crashed the run.
            let fields = text.dropFirst(2).split(
                maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" }
            )
            guard fields.count == 2 else {
                XCTFail("every line is a key and a value, separated by whitespace: \(text)")
                continue
            }
            parsed[String(fields[0])] = String(fields[1])
        }

        for key in ["PATCH_OFF", "KEY_PAGE_OFF", "KEY_PAGE_SIZE", "TEXT_END", "RO_OFF", "DATA_OFF", "BUILD_ID"] {
            XCTAssertNotNil(parsed[key], "gen_embed.py reads \(key)")
        }
        XCTAssertEqual(parsed["KEY_PAGE_SIZE"], "0x4000")
        XCTAssertEqual(parsed["PATCH_OFF"], "0x" + String(result.patchOffset, radix: 16))
        XCTAssertEqual(parsed["KEY_PAGE_OFF"], "0x" + String(result.keyPageOffset, radix: 16))
        XCTAssertEqual(parsed["TEXT_END"], "0x" + String(result.textEnd, radix: 16))
        XCTAssertEqual(parsed["RO_OFF"], "0x1000")
        XCTAssertEqual(parsed["DATA_OFF"], "0x2000")
        // The build ID is the first 0x10 bytes of the 0x20-byte module ID, two hex
        // digits each: 16 bytes of 0x11 is 32 characters, not 64.
        XCTAssertEqual(parsed["BUILD_ID"], String(repeating: "11", count: 16))
    }

    // MARK: - Arithmetic

    func testRoundUpRefusesToWrap() {
        XCTAssertEqual(try NSORewriter.roundUp(0, 0x1000), 0)
        XCTAssertEqual(try NSORewriter.roundUp(1, 0x1000), 0x1000)
        XCTAssertEqual(try NSORewriter.roundUp(0x1000, 0x1000), 0x1000)
        XCTAssertThrowsError(try NSORewriter.roundUp(UInt64.max, 0x1000))
    }
}
