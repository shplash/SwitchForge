import Foundation

func require(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() { fatalError(message) }
}

func parse(_ bytes: [UInt8]) -> (String?, SFModuleIndex) {
    var result = SFModuleIndex()
    let error = bytes.withUnsafeBufferPointer {
        sf_module_index_read($0.baseAddress, $0.count, &result)
    }
    return (error.map { String(cString: $0) }, result)
}

func makeModule(_ name: String, _ fill: UInt8, withPatch: Bool) throws -> EmbedPlanner.ModulePlan {
    var image = [UInt8](repeating: 0, count: withPatch ? 0xC000 : 0x8000)
    image[0] = fill
    image[0x4003] = fill + 1
    if withPatch { image[0x8000] = fill + 2 }
    let fixups = "# BUILD_ID\t0102030405060708090a0b0c0d0e0f10\n# TEXT_END\t0x1000\n# PATCH_OFF\t0x8000\n"
    return try EmbedPlanner.plan(fixups: fixups, patched: image, name: name)
}

let plan = EmbedPlanner.Plan(modules: [
    try makeModule("main", 0x11, withPatch: true),
    try makeModule("sdk", 0x21, withPatch: false),
])
let embedding = try EmbedPlanner.embed(for: plan)
let fixture = SyntheticMachO.buildWithGameSections(textSectionNames: ["__dmcode"], gameSectionSize: 0x20000)
let rewritten = try MachOWriter.write(embedding.payload, toSectionIn: "__TEXT", section: "__dmcode",
                                    of: fixture.bytes, fileLength: fixture.fileLength)
let section = rewritten.image.section("__TEXT", "__dmcode")!
let region = Array(rewritten.bytes[Int(section.offset)..<(Int(section.offset) + Int(section.size))])
let (error, index) = parse(region)
require(error == nil, error ?? "unexpected module index error")
require(index.count == 2, "wrong module count")
let main = index.modules.0
let sdk = index.modules.1
require(withUnsafeBytes(of: main.name) { String(decoding: $0.prefix(4), as: UTF8.self) } == "main", "wrong first name")
require(withUnsafeBytes(of: sdk.name) { String(decoding: $0.prefix(3), as: UTF8.self) } == "sdk", "wrong second name")
require(withUnsafeBytes(of: main.build_id) { Array($0) } == (1...16).map { UInt8($0) }, "wrong build ID")
require(main.image_base == 0x4000 && main.image_size == 0xc000, "wrong stored image range")
require(main.text_end == 0x1000 && main.patch_offset == 0x8000, "wrong guest offsets")
require(main.text.offset == 0x4000 && main.text.length == 0x4000, "wrong signed text range")
require(main.data.offset == 0x8000 && main.data.length == 0x4000, "wrong padded data range")
require(main.patch.offset == 0xc000 && main.patch.length == 0x4000, "wrong aligned patch range")
require(sdk.image_base == 0x10000 && sdk.patch_offset == 0x8000, "wrong second module range")
require(region[Int(main.text.offset)] == 0x11, "text bytes disagree")
require(region[Int(main.data.offset) + 3] == 0x12, "data bytes disagree")
require(region[0x8004..<0xc000].allSatisfy { $0 == 0 }, "alignment padding is not zero")
require(region[Int(main.patch.offset)] == 0x13 && region[Int(main.patch.offset) + 0x3FFF] == 0,
        "patch bytes disagree")
require(region[Int(sdk.data.offset) + 3] == 0x22, "second module data disagrees")

let firstModule = 32
let secondModule = 104
let firstPiece = 176
let cases: [(String, Int, [UInt8])] = [
    ("magic", 0, [0]),
    ("version", 8, [2]),
    ("header flags", 12, [1]),
    ("empty index", 16, [0]),
    ("module count", 16, [255]),
    ("piece count", 20, [5]),
    ("record size", 24, [0]),
    ("reserved header field", 28, [1]),
    ("path character", firstModule, [47]),
    ("name padding", firstModule + 5, [65]),
    ("duplicate name", secondModule, Array("main".utf8)),
    ("missing build ID", firstModule + 16, Array(repeating: 0, count: 16)),
    ("reused piece index", secondModule + 32, [0]),
    ("reserved-region overlap", firstModule + 41, [0]),
    ("module overlap", secondModule + 40, [0, 0x80, 0]),
    ("module size overflow", firstModule + 48, Array(repeating: 255, count: 8)),
    ("text alignment", firstModule + 56, [1]),
    ("patch alignment", firstModule + 64, [1]),
    ("section name", firstPiece, [88]),
    ("piece offset", firstPiece + 16, [1]),
    ("piece size overflow", firstPiece + 24, Array(repeating: 255, count: 8)),
    ("unsupported piece flags", firstPiece + 32, [3]),
    ("reserved piece field", firstPiece + 36, [1]),
    ("writable piece marked executable", firstPiece + 40 + 32, [1]),
]
for (name, offset, replacement) in cases {
    var invalid = region
    invalid.replaceSubrange(offset..<(offset + replacement.count), with: replacement)
    let (failure, result) = parse(invalid)
    require(failure != nil && result.count == 0, "accepted \(name)")
}
for length in [0, 7, 32, 4095, 0x17000] {
    let (failure, result) = parse(Array(region.prefix(length)))
    require(failure != nil && result.count == 0, "accepted truncated section with \(length) bytes")
}
print("Swift-to-C module index: 1 valid image and \(cases.count + 5) rejected cases")
