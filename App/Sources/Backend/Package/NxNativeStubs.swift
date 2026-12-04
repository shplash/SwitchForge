// Adapted from NxNative dm/tools/patch_nso.py and nso_asm.py at
// a2b819fd787a7370776edce5936e6a9577961150. The Swift subset uses the vendored
// loader/entry ABI, checked immediate ranges and fixed-size pre-sign output only.
//
// MIT License
// Copyright (c) 2026 seedds
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all
// copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.

/// Generates position-independent bytes. No executable memory is allocated here.
struct NxNativeStubs {
    enum Slot: UInt32, CaseIterable {
        case x18, tls, tlr, gate

        var label: String {
            switch self {
            case .x18: return "K18"
            case .tls: return "KTLS"
            case .tlr: return "KTLR"
            case .gate: return "KGATE"
            }
        }
    }

    private static let switchCTRProfile: UInt32 = 0x8444_C004
    private struct Gate {
        let returnOffset: Int64
        let kind: String
        let argument: UInt32
        let site: UInt64

        var row: String {
            let ret = (returnOffset < 0 ? "-0x" : "0x") + String(returnOffset.magnitude, radix: 16)
            return "\(ret)\t\(kind)\t\(argument)\t0x\(String(site, radix: 16))\n"
        }
    }

    let patchOffset: Int64
    let keyPage: Int64
    let capacity: Int
    private(set) var bytes: [UInt8] = []
    private var gates: [Gate] = []
    var gateTable: String { gates.map(\.row).joined() }

    init(patchOffset: Int64, keyPage: Int64, capacity: Int) {
        self.patchOffset = patchOffset
        self.keyPage = keyPage
        self.capacity = capacity
    }

    mutating func rewrite(_ word: UInt32, at site: UInt64) throws -> UInt32? {
        let start = patchOffset + Int64(bytes.count)
        let r = word & 31
        let opcode = word & NSORewriter.systemRegisterMask
        var gate: (kind: String, arg: UInt32)?
        var stub: [UInt32]
        if word & NSORewriter.supervisorCallMask == NSORewriter.supervisorCallValue {
            gate = ("svc", (word >> 5) & 0xFFFF)
            stub = try gateStub(start: start)
        } else {
            switch opcode {
            case NSORewriter.mrsCounter, NSORewriter.mrsVirtualCounter:
                if r == 31 { return 0xD503_201F } // XZR discards the read, not a gate frame index
                guard r < 29 else { throw NSORewriter.Error.unsupportedSystemInstruction(site, word) }
                gate = (opcode == NSORewriter.mrsCounter ? "cntpct" : "cntvct", r)
                stub = try gateStub(start: start)
            case NSORewriter.mrsCacheType:
                if r == 31 { return 0xD503_201F }
                if r == 18 {
                    stub = try storeSwitchCTRInX18(start: start)
                } else {
                    stub = [Self.movzW(Self.switchCTRProfile, register: r),
                            Self.movkW(Self.switchCTRProfile, register: r)]
                }
            case NSORewriter.mrsThreadPointer, NSORewriter.mrsThreadLocalRegion:
                if r == 31 { return 0xD503_201F }
                let slot: Slot = opcode == NSORewriter.mrsThreadPointer ? .tls : .tlr
                if r == 18 {
                    stub = try copySlot(from: slot, to: .x18, start: start)
                } else {
                    let temp: UInt32 = r == 16 ? 17 : 16
                    stub = [Self.adjust(-32), Self.spill(temp, at: 0)]
                    stub += try slotAddress(base: r, temp: temp, slot: slot, pc: start + 8)
                    stub += [Self.ldr(r, r), Self.spill(temp, at: 0, load: true), Self.adjust(32)]
                }
            case NSORewriter.msrThreadPointer:
                if r == 18 {
                    stub = try copySlot(from: .x18, to: .tls, start: start)
                } else {
                    let address: UInt32 = r == 16 ? 15 : 16
                    let temp: UInt32 = r == 17 ? 15 : 17
                    stub = [Self.adjust(-32), Self.spill(address, at: 0), Self.spill(temp, at: 8)]
                    stub += try slotAddress(base: address, temp: temp, slot: .tls, pc: start + 12)
                    stub += [Self.str(r, address), Self.spill(temp, at: 8, load: true),
                             Self.spill(address, at: 0, load: true), Self.adjust(32)]
                }
            case NSORewriter.msrThreadLocalRegion:
                // TPIDRRO_EL0 is architecturally read-only at EL0.
                throw NSORewriter.Error.unsupportedSystemInstruction(site, word)
            default:
                return nil
            }
        }

        let branch = try Self.branch(from: Int64(site), to: start)
        stub.append(try Self.branch(from: start + Int64(stub.count * 4), to: Int64(site) + 4))
        guard stub.count * 4 <= capacity - bytes.count else { throw NSORewriter.Error.patchTooLarge }
        if let gate {
            // _dm_gate restores x0...x28 except the host's x18; gate_dispatch writes
            // a counter result for x18 into K18. It cannot return a value in x29/x30.
            guard gates.count < 8192 else { throw NSORewriter.Error.tooManyGates }
            gates.append(Gate(returnOffset: start + 32, kind: gate.kind, argument: gate.arg, site: site))
        }
        for word in stub {
            for i in 0..<4 { bytes.append(UInt8(truncatingIfNeeded: word >> (i * 8))) }
        }
        return branch
    }

    mutating func appendKingCTRProbe(words: [UInt32], at site: UInt64) throws {
        guard words == [0xD53B_0029, 0x5310_4D29, 0x5280_008A, 0x1AC9_2149] else {
            throw NSORewriter.Error.unsupportedSystemInstruction(site, words.first ?? 0)
        }
        let entry = patchOffset + Int64(bytes.count)
        let start = entry + 32
        var thunk: [UInt32] = [0xA9BF_7BFD, try Self.branch(from: entry + 4, to: start)]
        thunk += Array(words.dropFirst()) + [0x2A09_03E0, 0xA8C1_7BFD, 0xD65F_03C0]
        thunk += try gateStub(start: start)
        thunk.append(try Self.branch(from: start + 36, to: entry + 8))
        guard thunk.count * 4 <= capacity - bytes.count else { throw NSORewriter.Error.patchTooLarge }
        guard gates.count < 8192 else { throw NSORewriter.Error.tooManyGates }
        gates.append(Gate(returnOffset: start + 32, kind: "ctr", argument: 9, site: site))
        for word in thunk {
            for i in 0..<4 { bytes.append(UInt8(truncatingIfNeeded: word >> (i * 8))) }
        }
    }

    private func gateStub(start: Int64) throws -> [UInt32] {
        var words: [UInt32] = [0xA9BF_7BFD] // stp x29, x30, [sp, #-16]!
        words += try slotAddress(base: 30, temp: 29, slot: .gate, pc: start + 4)
        words += [Self.ldr(30, 30), Self.ldr(29, 31), 0xD63F_03C0, 0xA8C1_7BFD]
        // Restore the frame pointer before blr x30. The ldp after it is the gate ID.
        return words
    }

    private func copySlot(from: Slot, to: Slot, start: Int64) throws -> [UInt32] {
        // Avoid physical x18 completely. The guest's x18 lives in a TSD slot.
        var words = [Self.adjust(-32)]
        words += [Self.spill(16, at: 0), Self.spill(17, at: 8), Self.spill(15, at: 16)]
        words += try slotAddress(base: 16, temp: 17, slot: from, pc: start + 16)
        words.append(Self.ldr(15, 16))
        words += try slotAddress(base: 16, temp: 17, slot: to, pc: start + 36)
        words += [Self.str(15, 16), Self.spill(15, at: 16, load: true),
                  Self.spill(17, at: 8, load: true), Self.spill(16, at: 0, load: true),
                  Self.adjust(32)]
        return words
    }

    private func storeSwitchCTRInX18(start: Int64) throws -> [UInt32] {
        var words = [Self.adjust(-32)]
        words += [Self.spill(16, at: 0), Self.spill(17, at: 8), Self.spill(15, at: 16)]
        words += try slotAddress(base: 16, temp: 17, slot: .x18, pc: start + 16)
        words += [Self.movzW(Self.switchCTRProfile, register: 15),
                  Self.movkW(Self.switchCTRProfile, register: 15), Self.str(15, 16),
                  Self.spill(15, at: 16, load: true),
                  Self.spill(17, at: 8, load: true), Self.spill(16, at: 0, load: true), Self.adjust(32)]
        return words
    }

    private func slotAddress(base: UInt32, temp: UInt32, slot: Slot, pc: Int64) throws -> [UInt32] {
        // ADRP always uses 4 KB units, even inside a 16 KB Apple VM page.
        let distance = (keyPage >> 12) - ((pc + 4) >> 12)
        guard distance >= -(1 << 20), distance < (1 << 20) else {
            throw NSORewriter.Error.keyPageOutOfRange
        }
        let imm = UInt32(truncatingIfNeeded: distance) & 0x1F_FFFF
        let adrp = 0x9000_0000 | ((imm & 3) << 29) | ((imm >> 2) << 5) | temp
        return [NSORewriter.mrsThreadLocalRegion | base, adrp, Self.ldr(temp, temp, slot.rawValue),
                0x8B00_0000 | (temp << 16) | (base << 5) | base]
    }

    static func branch(from: Int64, to: Int64) throws -> UInt32 {
        let (distance, overflow) = to.subtractingReportingOverflow(from)
        guard !overflow, from % 4 == 0, to % 4 == 0,
              distance >= -(1 << 27), distance < (1 << 27) else {
            throw NSORewriter.Error.branchOutOfRange(from: from, to: to)
        }
        return 0x1400_0000 | (UInt32(truncatingIfNeeded: distance >> 2) & 0x03FF_FFFF)
    }

    private static func movzW(_ value: UInt32, register: UInt32) -> UInt32 {
        0x5280_0000 | ((value & 0xffff) << 5) | register
    }

    private static func movkW(_ value: UInt32, register: UInt32) -> UInt32 {
        0x72A0_0000 | (((value >> 16) & 0xffff) << 5) | register
    }

    private static func ldr(_ register: UInt32, _ base: UInt32, _ slot: UInt32 = 0) -> UInt32 {
        0xF940_0000 | (slot << 10) | (base << 5) | register
    }

    private static func str(_ register: UInt32, _ base: UInt32) -> UInt32 {
        0xF900_0000 | (base << 5) | register
    }

    private static func spill(_ register: UInt32, at byteOffset: Int, load: Bool = false) -> UInt32 {
        (load ? 0xF840_0000 : 0xF800_0000) | (UInt32(byteOffset & 0x1FF) << 12) | (31 << 5) | register
    }

    /// `sub sp, sp, #n` for a negative value and `add sp, sp, #n` for a positive one. Spilling
    /// stubs reserve 32 bytes so their saves remain within the frame and SP stays aligned across calls.
    private static func adjust(_ bytes: Int) -> UInt32 {
        let immediate = UInt32(bytes.magnitude) << 10
        return (bytes < 0 ? 0xD100_03FF : 0x9100_03FF) | immediate
    }
}
