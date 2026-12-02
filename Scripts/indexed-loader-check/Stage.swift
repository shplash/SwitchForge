import Foundation

@main
struct IndexedRewriteFixture {
    static func module() -> NSO.Module {
        let initializedEnd: UInt32 = 0x8124
        let bss: UInt32 = 0x7000
        let sizes: [UInt32] = [0x18, 0x4000, initializedEnd - 0x8000]
        let segments = NSO.segmentNames.enumerated().map { index, name in
            NSO.Segment(name: name, fileOffset: 0, memoryOffset: UInt32(index * 0x4000),
                        size: sizes[index], storedSize: sizes[index], compressed: false, hashed: false)
        }
        var image = [UInt8](repeating: 0, count: Int(initializedEnd))
        func word(_ at: Int, _ value: UInt32) { NSORewriter.writeU32(&image, at, value) }
        word(0, 0x1400_0002)
        word(4, 0x4000)
        word(8, 0xD400_0801)
        word(12, 0xD53B_E034)
        word(16, 0xD53B_E052)
        word(20, 0xD65F_03C0)
        word(0x4000, 0x3044_4F4D)
        word(0x4004, 0x100)
        word(0x4008, initializedEnd - 0x4000)
        word(0x400C, initializedEnd + bss - 0x4000)
        let dynamic: [(UInt32, UInt32)] = [(6, 0x4200), (5, 0x4218), (7, 0x4220), (8, 24), (9, 24)]
        for (index, pair) in dynamic.enumerated() {
            word(0x4100 + index * 16, pair.0)
            word(0x4108 + index * 16, pair.1)
        }
        word(0x4220, 0x8000)
        word(0x4228, 1027)
        word(0x4230, 0x8100)
        image[0x8100] = 0xA5
        image[Int(initializedEnd) - 1] = 0x5A
        return NSO.Module(header: NSO.Header(flags: 0, segments: segments, bssSize: bss,
                                            moduleID: Array(repeating: 0x11, count: 0x20)),
                          image: image, decompressed: [], hashesVerified: [])
    }

    static func main() throws {
        precondition(CommandLine.arguments.count == 2, "usage: stage-rewrite output-folder")
        let build = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let exefs = build.appendingPathComponent("extract/ExeFS", isDirectory: true)
        try FileManager.default.createDirectory(at: exefs, withIntermediateDirectories: true)
        for name in ["main", "main.npdm"] {
            try Data().write(to: exefs.appendingPathComponent(name))
        }
        let modules = try NSORewriteArtifacts.stage(in: build, isCancelled: { false }) { url in
            precondition(url.lastPathComponent == "main")
            return module()
        }
        precondition(modules.count == 1 && modules[0].name == "main")
        precondition(!modules[0].frontPatch && modules[0].storedBytes == 0x24000)
        precondition(modules[0].gateCount == 3 && modules[0].outstandingSites == 0)
        print("Synthetic indexed fixture intentionally starts with initializedEnd=0x8124, dataSize=0x124, bssEnd=0xf124; no guest geometry is repaired after rewriting")
    }
}
