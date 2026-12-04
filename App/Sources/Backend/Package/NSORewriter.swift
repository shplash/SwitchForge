import Foundation

/// Fixed-width pre-sign rewriting. The indexed converter still uses the diagnostic
/// path; the NxNative path produces loader-format bytes, not a launch decision.
enum NSORewriter {
    static let loadExclusiveMask: UInt32 = 0xBFFF_7C00
    static let loadExclusiveValue: UInt32 = 0x885F_7C00
    static let storeExclusiveMask: UInt32 = 0xBFE0_7C00
    static let storeExclusiveValue: UInt32 = 0x8800_7C00
    static let orderingBit: UInt32 = 0x0000_8000

    static let systemRegisterMask: UInt32 = 0xFFFF_FFE0
    static let mrsThreadPointer: UInt32 = 0xD53B_D040
    static let mrsThreadLocalRegion: UInt32 = 0xD53B_D060
    static let msrThreadPointer: UInt32 = 0xD51B_D040
    static let msrThreadLocalRegion: UInt32 = 0xD51B_D060
    static let mrsCounterFrequency: UInt32 = 0xD53B_E000
    static let mrsCounter: UInt32 = 0xD53B_E020 // CNTPCT_EL0, not CNTFRQ_EL0
    static let mrsVirtualCounter: UInt32 = 0xD53B_E040
    static let mrsCacheType: UInt32 = 0xD53B_0020
    static let supervisorCallMask: UInt32 = 0xFFE0_001F
    static let supervisorCallValue: UInt32 = 0xD400_0001

    static let stackAdjustMask: UInt32 = 0xFFC0_03FF
    static let stackSubtractValue: UInt32 = 0xD100_03FF
    static let stackAddValue: UInt32 = 0x9100_03FF

    static let keyPageSize: UInt64 = 0x4000
    static let pageAlignment = keyPageSize
    static let patchAlignment: UInt64 = 0x1_0000
    private static let trailingLimit: UInt64 = 0x0700_0000
    private static let frontReservation: Int64 = 0x0100_0000

    struct Rewrite {
        var offset: UInt64
        var before: UInt32
        var after: UInt32
        var kind: String
    }

    struct Outstanding {
        var kind: String
        var count = 0
        var firstOffsets: [UInt64] = []
        var why: String

        mutating func record(_ offset: UInt64) {
            count += 1
            if firstOffsets.count < 8 { firstOffsets.append(offset) }
        }
    }

    struct Result {
        var module: String
        var image: [UInt8]
        var patched: [UInt8]
        var fixups: String
        var textEnd: UInt64
        var readOnlyOffset: UInt64
        var dataOffset: UInt64
        var keyPageOffset: UInt64
        var patchOffset: UInt64
        var rewrites: [Rewrite]
        var outstanding: [Outstanding]
        var alreadyOrdered: Int
    }

    struct NxNativeResult {
        /// A positive patch follows the dense guest image. A front patch follows
        /// page-rounded initialized bytes in the file, but maps before the base.
        let patched: [UInt8]
        let fixups: String
        let gates: String
        let patchOffset: Int64
        let patchFileOffset: UInt64
        let outstanding: [Outstanding]
    }

    enum Error: LocalizedError, Equatable {
        case noText
        case invalidLayout
        case invalidModuleHeader
        case textSharesWritablePage
        case imageLargerThanPatchArea(UInt64)
        case textEndNotAligned(UInt64)
        case branchOutOfRange(from: Int64, to: Int64)
        case keyPageOutOfRange
        case unsupportedSystemInstruction(UInt64, UInt32)
        case tooManyGates
        case patchTooLarge

        var errorDescription: String? {
            switch self {
            case .noText: return "The module has no text to rewrite."
            case .invalidLayout: return "The NSO segments do not match the initialized image."
            case .invalidModuleHeader: return "The NSO does not have a bounded MOD0 header."
            case .textSharesWritablePage: return "The NSO text shares a 16 KB page with writable data."
            case .imageLargerThanPatchArea(let n): return "The NSO output would exceed the rewrite size limit (\(n) bytes)."
            case .textEndNotAligned(let end): return "NSO text ends at an incomplete instruction (0x\(String(end, radix: 16)))."
            case .branchOutOfRange(let from, let to): return "NSO patch branch \(from) → \(to) is unaligned or out of range."
            case .keyPageOutOfRange: return "The NSO key page is outside ADRP reach of the patch area."
            case .unsupportedSystemInstruction(let offset, let word):
                return "Unsupported system instruction 0x\(String(word, radix: 16)) at 0x\(String(offset, radix: 16))."
            case .tooManyGates: return "This module exceeds the NxNative gate table limit."
            case .patchTooLarge: return "The NSO patch exceeds its reserved span."
            }
        }
    }

    private struct Geometry {
        let textEnd: UInt64
        let ro: UInt64
        let data: UInt64
        let keyPage: UInt64
        let trailingPatch: UInt64

        init(_ module: NSO.Module) throws {
            let segments = module.header.segments
            guard let text = segments.first, text.size > 0 else { throw Error.noText }
            textEnd = text.memoryEnd
            guard textEnd % 4 == 0 else { throw Error.textEndNotAligned(textEnd) }
            guard segments.count == 3, text.memoryOffset == 0,
                  module.header.moduleID.count == NSO.moduleIDBytes,
                  segments[2].memoryEnd == UInt64(module.image.count) else { throw Error.invalidLayout }
            ro = UInt64(segments[1].memoryOffset)
            data = UInt64(segments[2].memoryOffset)
            guard textEnd <= ro, segments[1].memoryEnd <= data else { throw Error.invalidLayout }
            keyPage = try roundUp(UInt64(module.image.count) + UInt64(module.header.bssSize), pageAlignment)
            trailingPatch = try roundUp(keyPage + keyPageSize, patchAlignment)
        }

        func fixups(patch: Int64, buildID: String, nxNativeFileLength: UInt64? = nil) -> String {
            let hexPatch = (patch < 0 ? "-0x" : "0x") + String(patch.magnitude, radix: 16)
            var lines = [
                "# PATCH_OFF\t\(hexPatch)",
                "# KEY_PAGE_OFF\t0x\(String(keyPage, radix: 16))",
                "# KEY_PAGE_SIZE\t0x4000",
                "# TEXT_END\t0x\(String(textEnd, radix: 16))",
                "# RO_OFF\t0x\(String(ro, radix: 16))",
                "# DATA_OFF\t0x\(String(data, radix: 16))",
                "# BUILD_ID\t\(buildID)"
            ]
            if let length = nxNativeFileLength {
                if patch < 0 {
                    lines += [
                        "# IMAGE_SIZE\t0x\(String(keyPage + keyPageSize, radix: 16))",
                        "# FILE_IMAGE_LEN\t0x\(String(length, radix: 16))"
                    ]
                }
                // loader.c reads these fields as decimal after a literal tab. Do
                // not emit them for diagnostics: those bytes still have raw SVCs.
                lines += NxNativeStubs.Slot.allCases.map { "# KEY_\($0.label)_IDX\t\($0.rawValue)" }
            }
            return lines.joined(separator: "\n") + "\n"
        }
    }

    static func rewrite(module: NSO.Module, name: String) throws -> Result {
        let layout = try Geometry(module)
        guard layout.trailingPatch <= NSO.maxLoadedBytes else {
            throw Error.imageLargerThanPatchArea(layout.trailingPatch)
        }
        let scan = try scanText(module.image, end: layout.textEnd)
        var patched = scan.image
        patched.append(contentsOf: repeatElement(0, count: Int(layout.trailingPatch) - patched.count))
        return Result(
            module: name, image: scan.image, patched: patched,
            fixups: layout.fixups(patch: Int64(layout.trailingPatch), buildID: module.header.buildID),
            textEnd: layout.textEnd, readOnlyOffset: layout.ro, dataOffset: layout.data,
            keyPageOffset: layout.keyPage, patchOffset: layout.trailingPatch, rewrites: scan.rewrites,
            outstanding: scan.outstanding, alreadyOrdered: scan.alreadyOrdered
        )
    }

    /// An opt-in producer for the vendored loader ABI, not the DMMODIDX launch path.
    /// Stubs and sidecars must stay together. Callers must validate the complete code
    /// layout, counted-but-unhandled sites, and process-wide gate budget before use.
    static func rewriteForNxNative(module: NSO.Module) throws -> NxNativeResult {
        let layout = try Geometry(module)
        guard try roundUp(layout.textEnd, pageAlignment) <= layout.data else {
            throw Error.textSharesWritablePage
        }
        // Word 1 is the MOD0 pointer, not an instruction. MOD0 can also be in text.
        let mod0 = UInt64(readU32(module.image, 4))
        let mod0End = mod0 + 0x1C
        guard layout.textEnd >= 8, mod0 >= 8, mod0 % 4 == 0,
              mod0End <= UInt64(module.image.count), mod0 >= layout.textEnd || mod0End <= layout.textEnd,
              readU32(module.image, Int(mod0)) == 0x3044_4F4D else { throw Error.invalidModuleHeader }

        let front = layout.trailingPatch > trailingLimit
        let patchOffset = front ? -frontReservation : Int64(layout.trailingPatch)
        let fileOffset: UInt64
        if front {
            fileOffset = try roundUp(UInt64(module.image.count), pageAlignment)
        } else {
            fileOffset = layout.trailingPatch
        }
        guard fileOffset <= NSO.maxLoadedBytes else { throw Error.imageLargerThanPatchArea(fileOffset) }
        var stubs = NxNativeStubs(patchOffset: patchOffset, keyPage: Int64(layout.keyPage),
                                 capacity: Int(frontReservation))
        var scan = try scanText(module.image, end: layout.textEnd, mod0: mod0..<mod0End) { word, offset in
            try stubs.rewrite(word, at: offset)
        }
        if module.header.buildID == "0023a1b06130cd795f7bc4613772af0a", layout.textEnd >= 0x13bb74 {
            let words = (0..<4).map { readU32(module.image, 0x13bb64 + $0 * 4) }
            try stubs.appendKingCTRProbe(words: words, at: 0x13bb64)
        }
        let paddedPatchSize = try roundUp(UInt64(stubs.bytes.count), pageAlignment)
        guard fileOffset + paddedPatchSize <= NSO.maxLoadedBytes else {
            throw Error.imageLargerThanPatchArea(fileOffset + paddedPatchSize)
        }
        scan.image.append(contentsOf: repeatElement(0, count: Int(fileOffset) - scan.image.count))
        scan.image.append(contentsOf: stubs.bytes)
        scan.image.append(contentsOf: repeatElement(0, count: Int(paddedPatchSize) - stubs.bytes.count))
        return NxNativeResult(
            patched: scan.image,
            fixups: layout.fixups(patch: patchOffset, buildID: module.header.buildID, nxNativeFileLength: fileOffset),
            gates: stubs.gateTable, patchOffset: patchOffset, patchFileOffset: fileOffset, outstanding: scan.outstanding
        )
    }

    private enum Site: CaseIterable, Hashable {
        case tls, tlr, cntpct, cntvct, cntfrq, ctr, svc, stack

        var report: Outstanding {
            switch self {
            case .tls: return Outstanding(kind: "mrs/msr tpidr_el0", why: "Needs the host TLS slot.")
            case .tlr: return Outstanding(kind: "mrs/msr tpidrro_el0", why: "Needs the host TLR slot.")
            case .cntpct: return Outstanding(kind: "mrs cntpct_el0", why: "Needs the host counter gate.")
            case .cntvct: return Outstanding(kind: "mrs cntvct_el0", why: "Needs the host counter gate.")
            case .cntfrq: return Outstanding(kind: "mrs cntfrq_el0", why: "Must match the guest clock frequency.")
            case .ctr: return Outstanding(kind: "mrs ctr_el0", why: "Needs guest cache geometry.")
            case .svc: return Outstanding(kind: "svc", why: "Needs the Horizon service gate.")
            case .stack: return Outstanding(kind: "misaligned sp adjustment", why: "Needs matching frame analysis.")
            }
        }

        static func classify(_ word: UInt32) -> Site? {
            switch word & systemRegisterMask {
            case mrsThreadPointer, msrThreadPointer: return .tls
            case mrsThreadLocalRegion, msrThreadLocalRegion: return .tlr
            case mrsCounter: return .cntpct
            case mrsVirtualCounter: return .cntvct
            case mrsCounterFrequency: return .cntfrq
            case mrsCacheType: return .ctr
            default: break
            }
            if word & supervisorCallMask == supervisorCallValue { return .svc }
            let adjust = word & stackAdjustMask
            if (adjust == stackSubtractValue || adjust == stackAddValue), ((word >> 10) & 15) != 0 {
                return .stack
            }
            return nil
        }
    }

    private struct Scan {
        var image: [UInt8]
        var rewrites: [Rewrite] = []
        var outstanding: [Outstanding] = []
        var alreadyOrdered = 0
    }

    private static func scanText(
        _ input: [UInt8], end: UInt64, mod0: Range<UInt64>? = nil,
        emit: ((UInt32, UInt64) throws -> UInt32?)? = nil
    ) throws -> Scan {
        var result = Scan(image: input)
        var reports: [Site: Outstanding] = [:]
        for offset in stride(from: 0, to: Int(end), by: 4) {
            let address = UInt64(offset)
            if let mod0, offset == 4 || mod0.contains(address) { continue }
            let word = readU32(input, offset)
            let isLoad = (word & loadExclusiveMask) == loadExclusiveValue
            if isLoad || (word & storeExclusiveMask) == storeExclusiveValue {
                if word & orderingBit != 0 {
                    result.alreadyOrdered += 1
                } else {
                    let replacement = word | orderingBit
                    writeU32(&result.image, offset, replacement)
                    if emit == nil {
                        result.rewrites.append(Rewrite(offset: address, before: word, after: replacement,
                                                      kind: isLoad ? "LDXR -> LDAXR" : "STXR -> STLXR"))
                    }
                }
            } else if let site = Site.classify(word) {
                if let emit, let replacement = try emit(word, address) {
                    writeU32(&result.image, offset, replacement)
                } else {
                    reports[site, default: site.report].record(address)
                }
            }
        }
        result.outstanding = Site.allCases.compactMap { reports[$0] }
        return result
    }

    static func roundUp(_ value: UInt64, _ alignment: UInt64) throws -> UInt64 {
        guard alignment > 1 else { return value }
        let remainder = value % alignment
        guard remainder != 0 else { return value }
        let (sum, overflow) = value.addingReportingOverflow(alignment - remainder)
        guard !overflow else { throw Error.imageLargerThanPatchArea(value) }
        return sum
    }

    static func readU32(_ bytes: [UInt8], _ at: Int) -> UInt32 {
        guard at >= 0, at <= bytes.count - 4 else { return 0 }
        return UInt32(bytes[at]) | UInt32(bytes[at + 1]) << 8
            | UInt32(bytes[at + 2]) << 16 | UInt32(bytes[at + 3]) << 24
    }

    static func writeU32(_ bytes: inout [UInt8], _ at: Int, _ value: UInt32) {
        guard at >= 0, at <= bytes.count - 4 else { return }
        for i in 0..<4 { bytes[at + i] = UInt8(truncatingIfNeeded: value >> (8 * i)) }
    }
}
