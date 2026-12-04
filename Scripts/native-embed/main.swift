import Foundation

func require(_ condition: Bool, _ message: String) throws {
    if !condition { throw NSError(domain: "SwitchForgeEmbed", code: 1,
                                  userInfo: [NSLocalizedDescriptionKey: message]) }
}

let arguments = CommandLine.arguments
if arguments.count == 2 && arguments[1] == "--version" {
    print("SwitchForge production EmbedPlanner/MachOWriter tool v1")
    exit(0)
}
do {
    try require(arguments.count >= 5, "usage: sf-embed pack folder output-directory module... | write folder template executable module...")
    let writing = arguments[1] == "write"
    try require(writing || arguments[1] == "pack", "unknown command")
    try require(!writing || arguments.count >= 6, "write needs a template and executable path")
    let names = Array(arguments.dropFirst(writing ? 5 : 4))
    try require(!names.isEmpty && Set(names).count == names.count, "module names must be nonempty and unique")
    let folder = URL(fileURLWithPath: arguments[2], isDirectory: true)
    let plan = try EmbedPlanner.read(folder: folder, modules: names)
    let embedded = try EmbedPlanner.embed(for: plan)
    try require(embedded.version == 3 && embedded.manifest.modules.map(\.name) == names, "the complete requested module set must be represented by v3")
    let output = URL(fileURLWithPath: arguments[writing ? 4 : 3])
    try require(!FileManager.default.fileExists(atPath: output.path), "output already exists")
    var report: [String: Any] = [
        "index_version": embedded.version, "gate_count": embedded.gateCount,
        "payload_bytes": embedded.payload.count, "trimmed_zero_tail": embedded.trimmedTail,
        "modules": embedded.manifest.modules.map { module in
            ["name": module.name, "build_id": module.buildID, "image_size": module.imageSize,
             "text_end": module.textEnd, "patch_offset": module.patchOffset,
             "pieces": module.pieces.map { ["section": $0.section, "offset": $0.offset,
                                             "length": $0.length, "executable": $0.executable] }] as [String: Any]
        }
    ]
    if writing {
        let input = try [UInt8](Data(contentsOf: URL(fileURLWithPath: arguments[3])))
        let code = try MachOWriter.write(embedded.payload, toSectionIn: "__TEXT", section: "__dmcode", of: input)
        let metadata = try MachOWriter.write(embedded.gates, toSectionIn: "__TEXT", section: "__dmmeta", of: code.bytes)
        let image = try MachO.parse(metadata.bytes, fileLength: UInt64(metadata.bytes.count))
        try MachO.validate(image, fileLength: UInt64(metadata.bytes.count))
        try require(image.segments.filter(\.isExecutable).map(\.name) == ["__TEXT"], "only __TEXT may execute")
        for (name, payload) in [("__dmcode", embedded.payload), ("__dmmeta", embedded.gates)] {
            guard let section = image.section("__TEXT", name) else { throw EmbedPlanner.Failure.invalidEmbedding(name) }
            let start = Int(section.offset), end = Int(section.offset + section.size)
            try require(start % 0x4000 == 0 && section.address % 0x4000 == 0 &&
                        end <= metadata.bytes.count && payload.count <= Int(section.size), "invalid signed reservation")
            try require(Array(metadata.bytes[start..<(start + payload.count)]) == payload &&
                        metadata.bytes[(start + payload.count)..<end].allSatisfy { $0 == 0 }, "section read-back mismatch")
        }
        try Data(metadata.bytes).write(to: output, options: .withoutOverwriting)
        try require(try Data(contentsOf: output) == Data(metadata.bytes), "written executable read-back mismatch")
        report["executable_bytes"] = metadata.bytes.count
        report["signing"] = "modified executable requires fresh signing"
    } else {
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        var padded = embedded.payload
        padded.append(contentsOf: repeatElement(0, count: embedded.trimmedTail))
        try Data(padded).write(to: output.appendingPathComponent("dmcode.bin"), options: .withoutOverwriting)
        try Data(embedded.gates).write(to: output.appendingPathComponent("dmmeta.bin"), options: .withoutOverwriting)
    }
    let json = try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys, .prettyPrinted])
    if !writing { try json.write(to: output.appendingPathComponent("report.json"), options: .withoutOverwriting) }
    print(String(decoding: json, as: UTF8.self))
} catch {
    fputs("\(error.localizedDescription)\n", stderr)
    exit(1)
}
