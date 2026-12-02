import Foundation

/// Converter-only output. These loose files are not a trust boundary or a source
/// of executable pages. Keep them out of the legacy `rewrite/` link input.
enum NSORewriteArtifacts {
    static let directoryName = "rewrite-nxnative"
    /// The modules this converter rewrites, in the order Horizon loads them. `subsdk*` are
    /// game modules like the others: a symbol one defines can be imported by `main`, so none
    /// may be left out of the index.
    static let moduleNames = ["rtld", "main"] + (0...9).map { "subsdk\($0)" } + ["sdk"]
    private static let gateLimit = 8192 // process-wide limit in the vendored HLE

    struct Summary: Sendable {
        let name: String
        let frontPatch: Bool
        let storedBytes: Int
        let gateCount: Int
        let outstandingSites: Int
    }

    enum Failure: LocalizedError {
        case missingMain
        case module(String, String)
        case tooManyGates

        var errorDescription: String? {
            switch self {
            case .missingMain: return "The extracted ExeFS has no main module to rewrite."
            case .module(let name, let reason): return "\(name): \(reason)"
            case .tooManyGates: return "The modules exceed the vendored host's aggregate gate limit."
            }
        }
    }

    /// Publish the set in one rename. A failed module, cancelled build, or failed
    /// write cannot leave a partial result in the final directory. Retain at most
    /// one module's bytes at a time; only summaries escape its loop iteration.
    static func stage(
        in build: URL,
        isCancelled: () -> Bool,
        load: (URL) throws -> NSO.Module = NSO.load(url:)
    ) throws -> [Summary] {
        if isCancelled() { throw CancellationError() }
        let fm = FileManager.default
        let exefs = build.appendingPathComponent("extract/ExeFS", isDirectory: true)
        let names = moduleNames.filter { fm.fileExists(atPath: exefs.appendingPathComponent($0).path) }
        guard names.contains("main") else { throw Failure.missingMain }

        let destination = build.appendingPathComponent(directoryName, isDirectory: true)
        var staging = build.appendingPathComponent(".\(directoryName)-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: staging) }
#if os(iOS)
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        try staging.setResourceValues(resourceValues)
#endif

        var summaries: [Summary] = []
        var totalGates = 0
        for name in names {
            if isCancelled() { throw CancellationError() }
            let result: NSORewriter.NxNativeResult
            do {
                let module = try load(exefs.appendingPathComponent(name))
                result = try NSORewriter.rewriteForNxNative(module: module)
            } catch {
                throw Failure.module(name, error.localizedDescription)
            }
            if isCancelled() { throw CancellationError() }
            let gates = result.gates.split(separator: "\n").count
            guard gates <= gateLimit - totalGates else { throw Failure.tooManyGates }
            totalGates += gates
            try Data(result.patched).write(to: staging.appendingPathComponent("\(name).patched.bin"))
            try Data(result.fixups.utf8).write(to: staging.appendingPathComponent("\(name).fixups.tsv"))
            try Data(result.gates.utf8).write(to: staging.appendingPathComponent("\(name).gates.tsv"))
            summaries.append(Summary(name: name, frontPatch: result.patchOffset < 0,
                                     storedBytes: result.patched.count, gateCount: gates,
                                     outstandingSites: result.outstanding.reduce(0) { $0 + $1.count }))
        }
        if isCancelled() { throw CancellationError() }
        try fm.moveItem(at: staging, to: destination)
        return summaries
    }
}
