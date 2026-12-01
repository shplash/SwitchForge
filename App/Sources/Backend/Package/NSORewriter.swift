import Foundation

/// Rewrites a Switch code module so its instructions run on an Apple chip.
///
/// **What this is, and what it is not.** Upstream's rewriter is `patch_nso.py`, 2,069
/// lines of Python over the Capstone disassembler, and an iOS app can neither run
/// Python nor link Capstone. This is a Swift rewriter for the instruction classes whose
/// encoding is fixed enough to recognise without a disassembler — and it says exactly
/// which classes those are rather than implying it is the whole thing.
///
/// The split is the point:
///
/// - **Rewritten in place.** An exclusive access gains acquire/release ordering. That
///   is one bit in the instruction word, so it needs no patch area, changes no size and
///   moves nothing. `patch_nso.py`'s header describes why it matters: "ldxr* / ldxp →
///   ldaxr* / ldaxp, stxr* / stxp → stlxr* / stlxp: every exclusive access gets acquire
///   or release ordering (the games ran on the Switch's Cortex-A57 without it, Apple
///   cores need it)".
/// - **Found and reported, not rewritten.** The system-register reads and `svc` gates
///   need a stub in a patch area plus a host that answers it. Each site is counted and
///   its first offsets recorded, so the next step starts from a measurement.
/// - **Not attempted.** `x18` is the platform register on Apple systems and Horizon code
///   uses it freely. Finding every use of it needs a real decoder, and a partial scan
///   would miss sites silently — which is worse than saying it is not done.
///
/// **What the output is for.** `<name>.patched.bin` and `<name>.fixups.tsv` are the two
/// files `dm/ios/tools/gen_embed.py` reads, in its own layout, so a module this writes
/// can be embedded by upstream's toolchain unchanged.
enum NSORewriter {

    // MARK: - The instruction words this recognises

    /// `LDXR`/`LDAR`-class single-register load-exclusive, either width, either ordering.
    ///
    /// The mask clears the size bit (30), the ordering bit (15), `Rn` (9–5) and `Rt`
    /// (4–0), which are the fields that vary between the forms. What is left —
    /// `10 001000 01 0 11111 0 11111` — is `LDXR` and nothing else.
    static let loadExclusiveMask: UInt32 = 0xBFFF_7C00
    static let loadExclusiveValue: UInt32 = 0x885F_7C00

    /// `STXR`-class store-exclusive. The mask additionally clears `Rs` (20–16), which
    /// holds the status register the store writes its result to.
    static let storeExclusiveMask: UInt32 = 0xBFE0_7C00
    static let storeExclusiveValue: UInt32 = 0x8800_7C00

    /// The acquire/release bit in both forms: `o1`, bit 15. Setting it turns `LDXR`
    /// into `LDAXR` and `STXR` into `STLXR`.
    static let orderingBit: UInt32 = 0x0000_8000

    /// `MRS`/`MSR` of a system register, with `Rt` masked off.
    static let systemRegisterMask: UInt32 = 0xFFFF_FFE0
    /// `mrs Rt, tpidr_el0` — `S3_3_C13_C0_2`.
    static let mrsThreadPointer: UInt32 = 0xD53B_D040
    /// `mrs Rt, tpidrro_el0` — `S3_3_C13_C0_3`, Horizon's `ThreadLocalRegion`.
    static let mrsThreadLocalRegion: UInt32 = 0xD53B_D060
    /// `msr tpidr_el0, Rt`.
    static let msrThreadPointer: UInt32 = 0xD51B_D040
    /// `msr tpidrro_el0, Rt`.
    static let msrThreadLocalRegion: UInt32 = 0xD51B_D060
    /// `mrs Rt, cntpct_el0`, which has no Apple equivalent at the same address.
    static let mrsCounter: UInt32 = 0xD53B_E000

    /// `svc #imm16`: a supervisor call into Horizon's kernel, which does not exist here.
    static let supervisorCallMask: UInt32 = 0xFFE0_001F
    static let supervisorCallValue: UInt32 = 0xD400_0001

    /// `sub sp, sp, #imm12` and `add sp, sp, #imm12`, `sh = 0`.
    ///
    /// Apple's kernel faults on a misaligned stack pointer and Horizon's does not, so
    /// an immediate that is not a multiple of 16 is a crash waiting on this side. These
    /// are **found and counted, not rewritten**: rounding one changes the size of a
    /// stack frame, and doing that safely needs to know the frame's matching `add` and
    /// that nothing in between reaches past it. `patch_nso.py` does that analysis; this
    /// does not, so it reports instead of guessing.
    static let stackAdjustMask: UInt32 = 0xFFC0_03FF
    static let stackSubtractValue: UInt32 = 0xD100_03FF
    static let stackAddValue: UInt32 = 0x9100_03FF

    /// The page the host's key table lives in, and the alignment every piece needs.
    static let keyPageSize: UInt64 = 0x4000
    static let pageAlignment: UInt64 = keyPageSize
    static let patchAlignment: UInt64 = 0x1_0000

    // MARK: - What was found

    /// One instruction this changed, with both words so a reader can check it.
    struct Rewrite {
        var offset: UInt64
        var before: UInt32
        var after: UInt32
        /// `LDXR` → `LDAXR`, or `STXR` → `STLXR`.
        var kind: String
    }

    /// A class of instruction that needs a patch-area stub, counted rather than
    /// rewritten.
    struct Outstanding {
        var kind: String
        var count: Int
        /// The first few offsets, so the log names where they are without listing
        /// thousands.
        var firstOffsets: [UInt64]
        var why: String
    }

    struct Result {
        var module: String
        /// The module image: text, then ro and data at the offsets the header gives.
        var image: [UInt8]
        /// The file `gen_embed.py` reads: the image, its bss, the key page, then the
        /// patch area.
        var patched: [UInt8]
        /// `<name>.fixups.tsv`, in the layout `gen_embed.py` parses.
        var fixups: String
        var textEnd: UInt64
        var readOnlyOffset: UInt64
        var dataOffset: UInt64
        var keyPageOffset: UInt64
        var patchOffset: UInt64
        var rewrites: [Rewrite]
        var outstanding: [Outstanding]
        /// Words that are an exclusive access already carrying ordering, which this left
        /// exactly as they were.
        var alreadyOrdered: Int
    }

    enum Error: LocalizedError {
        case noText
        case imageLargerThanPatchArea(UInt64)
        case textEndNotAligned(UInt64)

        var errorDescription: String? {
            switch self {
            case .noText:
                return "The module has no text segment, so there are no instructions to rewrite."
            case .imageLargerThanPatchArea(let bytes):
                return "The module's image is \(bytes) bytes, past what one module's patch area can address."
            case .textEndNotAligned(let end):
                return "The text segment ends at 0x\(String(end, radix: 16)), which is not a whole number of "
                    + "instructions."
            }
        }
    }

    // MARK: - Rewriting

    /// Rewrites `module` and returns both files it produces.
    ///
    /// The walk is over the text segment only, one 32-bit word at a time, in address
    /// order. rodata and data are bytes, not instructions, and rewriting them would
    /// corrupt whatever happens to look like an opcode.
    static func rewrite(module: NSO.Module, name: String) throws -> Result {
        guard let text = module.header.segments.first, text.size > 0 else { throw Error.noText }
        let textEnd = UInt64(text.memoryEnd)
        guard textEnd % 4 == 0 else { throw Error.textEndNotAligned(textEnd) }
        guard textEnd <= UInt64(module.image.count) else { throw Error.noText }

        var image = module.image
        var rewrites: [Rewrite] = []
        var alreadyOrdered = 0
        var threadPointer: [UInt64] = []
        var threadRegion: [UInt64] = []
        var counter: [UInt64] = []
        var supervisor: [UInt64] = []
        var stackAdjust: [UInt64] = []

        var offset: UInt64 = 0
        while offset < textEnd {
            let at = Int(offset)
            let word = readU32(image, at)

            // 1. An exclusive access gains ordering. One bit, no size change, no stub.
            if (word & loadExclusiveMask) == loadExclusiveValue
                || (word & storeExclusiveMask) == storeExclusiveValue {
                if word & orderingBit != 0 {
                    // LDAXR/STLXR already: leave the word exactly as it is and say so,
                    // rather than counting a rewrite that changed nothing.
                    alreadyOrdered += 1
                } else {
                    let rewritten = word | orderingBit
                    writeU32(&image, at, rewritten)
                    let isLoad = (word & loadExclusiveMask) == loadExclusiveValue
                    rewrites.append(Rewrite(
                        offset: offset,
                        before: word,
                        after: rewritten,
                        kind: isLoad ? "LDXR -> LDAXR" : "STXR -> STLXR"
                    ))
                }
                offset += 4
                continue
            }

            // 2. The classes that need a stub. Counted, with the first offsets kept.
            if (word & systemRegisterMask) == mrsThreadPointer
                || (word & systemRegisterMask) == msrThreadPointer {
                if threadPointer.count < 8 { threadPointer.append(offset) }
                offset += 4
                continue
            }
            if (word & systemRegisterMask) == mrsThreadLocalRegion
                || (word & systemRegisterMask) == msrThreadLocalRegion {
                if threadRegion.count < 8 { threadRegion.append(offset) }
                offset += 4
                continue
            }
            if (word & systemRegisterMask) == mrsCounter {
                if counter.count < 8 { counter.append(offset) }
                offset += 4
                continue
            }
            if (word & supervisorCallMask) == supervisorCallValue {
                if supervisor.count < 8 { supervisor.append(offset) }
                offset += 4
                continue
            }
            if (word & stackAdjustMask) == stackSubtractValue
                || (word & stackAdjustMask) == stackAddValue {
                // Only an immediate that is not a multiple of 16 is a problem; a frame
                // already aligned is what Apple's kernel wants.
                let immediate = (word >> 10) & 0xFFF
                if immediate % 16 != 0, stackAdjust.count < 8 { stackAdjust.append(offset) }
                offset += 4
                continue
            }

            offset += 4
        }

        // The layout, in `patch_nso.py`'s order: image, bss, key page, patch area.
        let readOnlyOffset = UInt64(module.header.segments[1].memoryOffset)
        let dataOffset = UInt64(module.header.segments[2].memoryOffset)
        let withBSS = UInt64(image.count) + UInt64(module.header.bssSize)
        let keyPageOffset = try roundUp(withBSS, pageAlignment)
        let patchOffset = try roundUp(keyPageOffset + keyPageSize, patchAlignment)
        guard patchOffset <= UInt64(UInt32.max) * 4 else {
            throw Error.imageLargerThanPatchArea(patchOffset)
        }

        // No stub is emitted yet, so the patch area is empty and the file ends at
        // `patchOffset`. That is a shape `loader.c` accepts — it skips a zero-length
        // `vm_remap` — and `gen_embed.py` reads the empty `x1` piece without complaint.
        var patched = image
        patched.append(contentsOf: [UInt8](repeating: 0, count: Int(keyPageOffset) - image.count))
        patched.append(contentsOf: [UInt8](repeating: 0, count: Int(patchOffset) - Int(keyPageOffset)))
        guard UInt64(patched.count) == patchOffset else { throw Error.imageLargerThanPatchArea(patchOffset) }

        var outstanding: [Outstanding] = []
        func add(_ kind: String, _ offsets: [UInt64], _ why: String, count: Int) {
            guard count > 0 else { return }
            outstanding.append(Outstanding(kind: kind, count: count, firstOffsets: offsets, why: why))
        }
        add("mrs/msr tpidr_el0", threadPointer,
            "Horizon's thread pointer. Apple owns this register, so the access has to be "
                + "redirected to a slot the host keeps.", count: threadPointer.count)
        add("mrs/msr tpidrro_el0", threadRegion,
            "Horizon's ThreadLocalRegion pointer. Same reason, different slot.",
            count: threadRegion.count)
        add("mrs cntpct_el0", counter,
            "Horizon's counter has no Apple equivalent at this address; the host has to "
                + "answer it.", count: counter.count)
        add("svc", supervisor,
            "A supervisor call into Horizon's kernel, which does not exist on iOS. Each "
                + "one becomes a gate the host answers.", count: supervisor.count)
        add("misaligned sp adjustment", stackAdjust,
            "Apple's kernel faults on a misaligned stack pointer and Horizon's does not. "
                + "Rounding one changes a frame's size, which needs the frame's other end "
                + "found first, so these are reported rather than changed.",
            count: stackAdjust.count)

        return Result(
            module: name,
            image: image,
            patched: patched,
            fixups: fixupsText(
                patchOffset: patchOffset,
                keyPageOffset: keyPageOffset,
                textEnd: textEnd,
                readOnlyOffset: readOnlyOffset,
                dataOffset: dataOffset,
                buildID: module.header.buildID
            ),
            textEnd: textEnd,
            readOnlyOffset: readOnlyOffset,
            dataOffset: dataOffset,
            keyPageOffset: keyPageOffset,
            patchOffset: patchOffset,
            rewrites: rewrites,
            outstanding: outstanding,
            alreadyOrdered: alreadyOrdered
        )
    }

    /// `gen_embed.py` reads this with `dict(l[2:].split() for l in open(...))`, so each
    /// line is `# ` then a key and a hex value. The keys are the ones it asks for.
    static func fixupsText(
        patchOffset: UInt64,
        keyPageOffset: UInt64,
        textEnd: UInt64,
        readOnlyOffset: UInt64,
        dataOffset: UInt64,
        buildID: String
    ) -> String {
        var lines = [
            "# PATCH_OFF\t0x\(String(patchOffset, radix: 16))",
            "# KEY_PAGE_OFF\t0x\(String(keyPageOffset, radix: 16))",
            "# KEY_PAGE_SIZE\t0x\(String(keyPageSize, radix: 16))",
            "# TEXT_END\t0x\(String(textEnd, radix: 16))",
            "# RO_OFF\t0x\(String(readOnlyOffset, radix: 16))",
            "# DATA_OFF\t0x\(String(dataOffset, radix: 16))",
            "# BUILD_ID\t\(buildID)"
        ]
        lines.append("")
        return lines.joined(separator: "\n")
    }

    // MARK: - Arithmetic and little-endian access

    /// Rounds up to a multiple of `alignment`, refusing to wrap.
    static func roundUp(_ value: UInt64, _ alignment: UInt64) throws -> UInt64 {
        guard alignment > 1 else { return value }
        let remainder = value % alignment
        guard remainder != 0 else { return value }
        let (sum, overflow) = value.addingReportingOverflow(alignment - remainder)
        guard !overflow else { throw Error.imageLargerThanPatchArea(value) }
        return sum
    }

    static func readU32(_ bytes: [UInt8], _ at: Int) -> UInt32 {
        guard at >= 0, at + 4 <= bytes.count else { return 0 }
        return UInt32(bytes[at])
            | UInt32(bytes[at + 1]) << 8
            | UInt32(bytes[at + 2]) << 16
            | UInt32(bytes[at + 3]) << 24
    }

    static func writeU32(_ bytes: inout [UInt8], _ at: Int, _ value: UInt32) {
        guard at >= 0, at + 4 <= bytes.count else { return }
        bytes[at] = UInt8(truncatingIfNeeded: value)
        bytes[at + 1] = UInt8(truncatingIfNeeded: value >> 8)
        bytes[at + 2] = UInt8(truncatingIfNeeded: value >> 16)
        bytes[at + 3] = UInt8(truncatingIfNeeded: value >> 24)
    }
}
