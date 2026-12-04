import Foundation

func require(_ condition: @autoclosure () -> Bool, _ message: String) {
    precondition(condition(), message)
}

let arguments = CommandLine.arguments
require(arguments.count == 4 || arguments.count == 5, "usage: producer (write folder template output | verify folder executable)")
let writing = arguments[1] == "write"
require(writing ? arguments.count == 5 : arguments[1] == "verify" && arguments.count == 4, "invalid producer arguments")
let folder = URL(fileURLWithPath: arguments[2], isDirectory: true)
let original = try [UInt8](Data(contentsOf: folder.appendingPathComponent("main.patched.bin")))
let emptyOriginal = try [UInt8](Data(contentsOf: folder.appendingPathComponent("rtld.patched.bin")))
require(original.count == 0x24000, "unexpected synthetic rewrite size")
require(emptyOriginal.count == 0x20000, "empty-patch rewrite is not exactly PATCH_OFF bytes")
require(MachO.readU32(original, 0x4008) == 0x4124 && MachO.readU32(original, 0x400c) == 0xb124, "fixture must begin with intentional 0x8124 initialized and 0xf124 BSS endpoints")
require(MachO.readU32(emptyOriginal, 0x3008) == 0x3124 && MachO.readU32(emptyOriginal, 0x300c) == 0xa124, "empty-patch fixture has unexpected MOD0 initialized/BSS endpoints")
require(
    emptyOriginal[0x3fff] == 0x6b && emptyOriginal[0x100] == 0xe0 && emptyOriginal[0x101] == 0x34 &&
        emptyOriginal[0x102] == 0x8a && emptyOriginal[0x103] == 0x52 && emptyOriginal[0x104] == 0xc0 &&
        emptyOriginal[0x105] == 0x03 && emptyOriginal[0x106] == 0x5f && emptyOriginal[0x107] == 0xd6 &&
        emptyOriginal[0x5000] == 0xa7 && emptyOriginal[0x6123] == 0x5c,
    "empty-patch initialized markers changed"
)
require(MachO.readU32(original, 0x4008) == 0x4124 && original[0x8123] == 0x5a && original[0x8124..<0xc000].allSatisfy { $0 == 0 }, "initialized content or page padding changed")
let plan = try EmbedPlanner.read(folder: folder, modules: ["rtld", "main"])
let embedded = try EmbedPlanner.embed(for: plan)
require(embedded.version == 3 && embedded.gateCount == 4, "real rewrite did not produce indexed gates")
require(embedded.manifest.modules.count == 2, "expected empty-patch rtld followed by gated main")
let emptyModule = embedded.manifest.modules[0]
let module = embedded.manifest.modules[1]
require(emptyModule.name == "rtld" && emptyModule.patchOffset == 0x20000 && emptyModule.imageSize == 0x20000, "empty module must retain true PATCH_OFF and zero patch image extent")
require(emptyModule.buildID == String(repeating: "22", count: 16), "unexpected empty module build ID")
require(module.name == "main" && module.patchOffset == 0x20000 && module.imageSize == 0x24000, "unexpected gated module geometry")
require(module.buildID == String(repeating: "11", count: 16), "unexpected gated module build ID")
require(embedded.payload.count + embedded.trimmedTail == 0x1c000, "indexed payload is not sparse")
require(embedded.gates.count == 192, "unexpected gate table size")
let offsets = [0x4000, 0x8000, 0xc000, 0xc000, 0x10000, 0x18000]
let lengths = [0x4000, 0x4000, 0, 0x4000, 0x8000, 0x4000]
let guestOffsets = [0, 0x4000, 0x8000, 0, 0x4000, 0x20000]

func verifyPieces(_ code: [UInt8]) {
    require(code.count >= 0x1c000, "reservation does not cover declared piece tails")
    require(Array(code[0..<8]) == Array("DMMODIDX".utf8) && MachO.readU32(code, 8) == 3, "not an encoded v3 index")
    require(MachO.readU32(code, 16) == 2 && MachO.readU32(code, 20) == 6, "unexpected encoded counts")
    require(code[0x1000..<0x4000].allSatisfy { $0 == 0 }, "initial index padding was not retained")
    require(MachO.readU32(code, 64 + 36) == 3 && MachO.readU32(code, 64 + 44) == 0, "empty module must carry three pieces and zero gates")
    require(MachO.readU64(code, 64 + 56) == 0x20000 && MachO.readU64(code, 64 + 64) == 0x20000, "empty patch must preserve PATCH_OFF and image size")
    require(MachO.readU64(code, 64 + 72) == 0x8000 && MachO.readU64(code, 64 + 96) == 0x10000 && MachO.readU64(code, 64 + 104) == 0x2540 && MachO.readU64(code, 64 + 112) == 0x3000 && MachO.readU64(code, 64 + 120) == 0x5000, "rounded stored length or true TEXT/RO/DATA offsets changed")
    require(MachO.readU32(code, 64 + 144 + 32) == 3 && MachO.readU32(code, 64 + 144 + 40) == 0 && MachO.readU32(code, 64 + 144 + 44) == 4, "following module gate references changed")
    for i in 0..<6 {
        let record = 64 + 2 * 144 + i * 40
        require(MachO.readU32(code, record) == UInt32(i % 3 + 1), "piece kind differs from module layout")
        require(MachO.readU64(code, record + 16) == UInt64(offsets[i]), "encoded piece offset differs from packed layout")
        require(MachO.readU64(code, record + 24) == UInt64(lengths[i]), "encoded piece length differs from mapped page size")
    }
    require(offsets[2] == offsets[3] && lengths[2] == 0, "canonical zero patch descriptor must be aligned and not consume bytes before next module")
    require(Array(code[offsets[0]..<(offsets[0] + lengths[0])]) == Array(emptyOriginal[0..<0x4000]), "empty module text bytes changed")
    require(Array(code[offsets[1]..<(offsets[1] + lengths[1])]) == Array(emptyOriginal[0x4000..<0x8000]), "empty module initialized bytes changed")
    for i in 0..<3 {
        require(module.pieces[i].offset == UInt64(offsets[i + 3]) && module.pieces[i].length == UInt64(lengths[i + 3]), "manifest disagrees with main encoded records")
        require(Array(code[offsets[i + 3]..<(offsets[i + 3] + lengths[i + 3])]) == Array(original[guestOffsets[i + 3]..<(guestOffsets[i + 3] + lengths[i + 3])]), "main piece bytes differ from real NSORewriter output")
    }
    require(MachO.readU32(code, offsets[3] + 4) == 0x4000, "main MOD0 pointer moved")
    require(Array(code[offsets[4]..<(offsets[4] + 4)]) == Array("MOD0".utf8), "main MOD0 not at indexed W offset")
    require(MachO.readU64(code, 64 + 144 + 104) == 0x1000, "main must retain the original expanded TEXT extent")
    let nativeSites = [0x14, 0x100, 0x120, 0x140, 0x144, 0x148, 0x180, 0x184, 0x188,
                       0x1c0, 0x1c4, 0x200, 0x204, 0x240, 0x248, 0x24c, 0x280, 0x284,
                       0x288, 0x304, 0x308, 0x340, 0x344, 0x3c0, 0x3c4, 0x400, 0x404,
                       0x440, 0x444, 0x480, 0x484, 0x4c0, 0x4c4, 0x4c8, 0x500, 0x504, 0x584]
    for site in nativeSites {
        let instruction = MachO.readU32(code, offsets[3] + site)
        require(instruction >> 26 == 5, "native x18/TLS/CTR site was not rewritten")
        var words = Int64(instruction & 0x03ff_ffff)
        if words & 0x0200_0000 != 0 { words -= 0x0400_0000 }
        let target = Int64(site) + words * 4
        require(target >= 0x20000 && target < 0x24000, "native x18 branch misses signed patch")
    }
    for i in 0..<3 {
        let site = 8 + i * 4
        let instruction = MachO.readU32(code, offsets[3] + site)
        require(instruction >> 26 == 5, "rewritten gate site is not B")
        var displacement = Int64(instruction & 0x03ff_ffff)
        if displacement & 0x0200_0000 != 0 { displacement -= 0x0400_0000 }
        require(Int64(site) + displacement * 4 == Int64(0x20000 + i * 40), "rewritten branch misses real stub")
        require(MachO.readU32(code, offsets[5] + i * 40 + 28) == 0xd63f03c0, "indexed stub is not the real gate stub")
    }
}

var padded = embedded.payload
padded.append(contentsOf: repeatElement(0, count: embedded.trimmedTail))
verifyPieces(padded)
let input = try [UInt8](Data(contentsOf: URL(fileURLWithPath: arguments[3])))
let bytes: [UInt8]
if writing {
    let code = try MachOWriter.write(embedded.payload, toSectionIn: "__TEXT", section: "__dmcode", of: input)
    let meta = try MachOWriter.write(embedded.gates, toSectionIn: "__TEXT", section: "__dmmeta", of: code.bytes)
    bytes = meta.bytes
} else {
    bytes = input
}
let image = try MachO.parse(bytes, fileLength: UInt64(bytes.count))
try MachO.validate(image, fileLength: UInt64(bytes.count))
require(image.segments.filter { $0.isExecutable }.map(\.name) == ["__TEXT"], "only __TEXT may execute")
for (name, payload) in [("__dmcode", embedded.payload), ("__dmmeta", embedded.gates)] {
    guard let section = image.section("__TEXT", name) else { preconditionFailure("missing real section \(name)") }
    require(section.address % 0x4000 == 0 && section.offset % 0x4000 == 0, "unaligned signed section")
    let start = Int(section.offset)
    let end = start + Int(section.size)
    require(end <= bytes.count && payload.count <= Int(section.size), "section capacity exceeded")
    require(Array(bytes[start..<(start + payload.count)]) == payload, "MachOWriter section read-back mismatch")
    require(bytes[(start + payload.count)..<end].allSatisfy { $0 == 0 }, "reservation tail is not zero")
    if name == "__dmcode" { verifyPieces(Array(bytes[start..<end])) }
    print("\(name) file=0x\(String(section.offset, radix: 16)) address=0x\(String(section.address, radix: 16)) capacity=\(section.size)")
}
if writing {
    try Data(bytes).write(to: URL(fileURLWithPath: arguments[4]))
} else {
    require(image.codeSignature != nil, "signed executable has no LC_CODE_SIGNATURE")
}
print("Verified real rewrite bytes at encoded offsets, three counter/service stubs, the SPIN backedge and both MachOWriter sections")
