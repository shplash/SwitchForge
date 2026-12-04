import Foundation

@main
struct IndexedRewriteFixture {
    static func main() throws {
        precondition(CommandLine.arguments.count == 2, "usage: stage-rewrite output-folder")
        let build = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let exefs = build.appendingPathComponent("extract/ExeFS", isDirectory: true)
        for name in ["rtld", "main"] {
            let module = try NSO.load(url: exefs.appendingPathComponent(name))
            precondition(module.hashesVerified.count == 3)
            precondition(module.header.segments.allSatisfy(\.hashed))
        }
        let modules = try NSORewriteArtifacts.stage(in: build, isCancelled: { false })
        precondition(modules.map(\.name) == ["rtld", "main"])
        precondition(!modules[0].frontPatch && modules[0].storedBytes == 0x20000)
        precondition(modules[0].gateCount == 0 && modules[0].outstandingSites == 0)
        precondition(!modules[1].frontPatch && modules[1].storedBytes == 0x24000)
        precondition(modules[1].gateCount == 3 && modules[1].outstandingSites == 0)
        print("Hash-verified original NSOs with FDE-covered x18 execution functions; synthetic indexed fixture intentionally starts with initializedEnd=0x8124, dataSize=0x124, bssEnd=0xf124; no guest geometry is repaired after rewriting")
    }
}
