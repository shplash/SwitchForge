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
require(original.count == 0x24000, "unexpected synthetic rewrite size")
require(MachO.readU32(original, 0x4008) == 0x4124 && MachO.readU32(original, 0x400c) == 0xb124, "fixture must begin with intentional 0x8124 initialized and 0xf124 BSS endpoints")
require(original[0x8123] == 0x5a && original[0x8124..<0xc000].allSatisfy { $0 == 0 }, "initialized content or page padding changed")
let plan = try EmbedPlanner.read(folder: folder, modules: ["main"])
let embedded = try EmbedPlanner.embed(for: plan)
require(embedded.version == 3 && embedded.gateCount == 3, "real rewrite did not produce indexed gates")
require(embedded.manifest.modules.count == 1, "expected only the trailing main module")
let module = embedded.manifest.modules[0]
require(module.name == "main" && module.patchOffset == 0x20000 && module.imageSize == 0x24000, "unexpected guest geometry")
require(module.buildID == String(repeating: "11", count: 16), "unexpected build ID")
require(embedded.payload.count + embedded.trimmedTail == 0x24000, "indexed payload is not sparse")
require(embedded.gates.count == 160, "unexpected gate table size")
let offsets = [0x4000, 0x8000, 0x10000]
let lengths = [0x4000, 0x8000, 0x4000]
let guestOffsets = [0, 0x4000, 0x20000]

func verifyPieces(_ code: [UInt8]) {
    require(code.count >= 0x14000, "reservation does not cover declared piece tails")
    require(Array(code[0..<8]) == Array("DMMODIDX".utf8) && MachO.readU32(code, 8) == 3, "not an encoded v3 index")
    require(MachO.readU32(code, 16) == 1 && MachO.readU32(code, 20) == 3, "unexpected encoded counts")
    require(code[0x1000..<0x4000].allSatisfy { $0 == 0 }, "initial index padding was not retained")
    for i in 0..<3 {
        let record = 64 + 144 + i * 40
        require(MachO.readU64(code, record + 16) == UInt64(offsets[i]), "encoded piece offset differs from actual rewrite")
        require(MachO.readU64(code, record + 24) == UInt64(lengths[i]), "encoded piece length differs from mapped page size")
        require(module.pieces[i].offset == UInt64(offsets[i]) && module.pieces[i].length == UInt64(lengths[i]), "manifest disagrees with encoded records")
        require(Array(code[offsets[i]..<(offsets[i] + lengths[i])]) == Array(original[guestOffsets[i]..<(guestOffsets[i] + lengths[i])]), "indexed piece bytes differ from real NSORewriter output")
    }
    require(MachO.readU32(code, offsets[0] + 4) == 0x4000, "MOD0 pointer moved")
    require(Array(code[(offsets[1])..<(offsets[1] + 4)]) == Array("MOD0".utf8), "MOD0 not at indexed W offset")
    for i in 0..<3 {
        let site = 8 + i * 4
        let instruction = MachO.readU32(code, offsets[0] + site)
        require(instruction >> 26 == 5, "rewritten gate site is not B")
        var displacement = Int64(instruction & 0x03ff_ffff)
        if displacement & 0x0200_0000 != 0 { displacement -= 0x0400_0000 }
        require(Int64(site) + displacement * 4 == Int64(0x20000 + i * 40), "rewritten branch misses real stub")
        require(MachO.readU32(code, offsets[2] + i * 40 + 28) == 0xd63f03c0, "indexed stub is not the real gate stub")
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
print("Verified real rewrite bytes at encoded offsets, three branches/stubs and both MachOWriter sections")
