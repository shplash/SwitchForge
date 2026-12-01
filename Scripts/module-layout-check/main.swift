import Foundation

func put(_ value: UInt64, at offset: Int, width: Int, in bytes: inout [UInt8]) {
    for i in 0..<width {
        bytes[offset + i] = UInt8(truncatingIfNeeded: value >> (8 * i))
    }
}

func fixturePlan() throws -> EmbedPlanner.Plan {
    let bssEnd = 0x2000000
    let patch = bssEnd + 0x4000
    var image = [UInt8](repeating: 0, count: patch + 4)
    put(0xd65f03c0, at: 0, width: 4, in: &image)
    put(0x100, at: 4, width: 4, in: &image)
    image.replaceSubrange(0x100..<0x104, with: "MOD0".utf8)
    put(0x4100 - 0x100, at: 0x104, width: 4, in: &image)
    put(0xb003 - 0x100, at: 0x108, width: 4, in: &image)
    put(UInt64(bssEnd - 0x100), at: 0x10c, width: 4, in: &image)
    let dynamic: [(UInt64, UInt64)] = [(5, 0x4218), (6, 0x4200), (7, 0x4300), (8, 48),
                                       (9, 24), (10, 1), (11, 24), (0, 0)]
    for (i, entry) in dynamic.enumerated() {
        put(entry.0, at: 0x4100 + i * 16, width: 8, in: &image)
        put(entry.1, at: 0x4108 + i * 16, width: 8, in: &image)
    }
    put(0x8000, at: 0x4300, width: 8, in: &image)
    put(1027, at: 0x4308, width: 8, in: &image)
    put(0x8020, at: 0x4310, width: 8, in: &image)
    put(UInt64(bssEnd - 8), at: 0x4318, width: 8, in: &image)
    put(1027, at: 0x4320, width: 8, in: &image)
    put(UInt64(patch), at: 0x4328, width: 8, in: &image)
    image[0x8020] = 0x5a
    image[0xb002] = 0xa5
    put(0xd65f03c0, at: patch, width: 4, in: &image)
    let fixups = "# BUILD_ID\t0102030405060708090a0b0c0d0e0f10\n# TEXT_END\t0x1000\n# PATCH_OFF\t0x\(String(patch, radix: 16))\n"
    return EmbedPlanner.Plan(modules: [try EmbedPlanner.plan(fixups: fixups, patched: image, name: "main")])
}

let args = CommandLine.arguments
precondition(args.count == 3, "usage: write-module-fixture (--section | template) output")
let sectionOnly = args[1] == "--section"
let template: [UInt8]
if sectionOnly {
    template = SyntheticMachO.buildWithGameSections(textSectionNames: ["__dmcode"], gameSectionSize: 0x20000).bytes
} else {
    template = try [UInt8](Data(contentsOf: URL(fileURLWithPath: args[1])))
}
let embedded = try EmbedPlanner.embed(for: fixturePlan())
let result = try MachOWriter.write(embedded.payload, toSectionIn: "__TEXT", section: "__dmcode", of: template)
let start = Int(result.written.fileOffset)
let output = sectionOnly ? Data(result.bytes[start..<(start + Int(result.written.capacity))]) : Data(result.bytes)
try output.write(to: URL(fileURLWithPath: args[2]))
