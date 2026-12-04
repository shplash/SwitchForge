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
        let diagnostics: [String]
    }

    static func diagnosticLines(for result: NSORewriter.NxNativeResult) -> [String] {
        var fields: [String: String] = [:]
        for line in result.fixups.split(separator: "\n") {
            let parts = line.drop(while: { $0 == "#" || $0.isWhitespace }).split(whereSeparator: \.isWhitespace)
            if parts.count >= 2 { fields[String(parts[0])] = String(parts[1]) }
        }
        let names = ["BUILD_ID", "TEXT_END", "RO_OFF", "DATA_OFF", "KEY_PAGE_OFF", "KEY_PAGE_SIZE", "PATCH_OFF"]
        var geometry = names.map { "\($0)=\(fields[$0] ?? "missing")" }.joined(separator: " ")
        let (patchLength, overflow) = UInt64(result.patched.count).subtractingReportingOverflow(result.patchFileOffset)
        geometry += " PATCH_FILE_OFF=0x\(String(result.patchFileOffset, radix: 16))"
            + " PATCH_LENGTH=\(overflow ? "invalid" : "0x" + String(patchLength, radix: 16))"
        if result.patched.count >= 16 {
            let mod0 = Int(NSORewriter.readU32(result.patched, 4))
            if mod0 >= 8, mod0 <= result.patched.count - 16 {
                let initializedEnd = Int64(mod0) + Int64(Int32(bitPattern: NSORewriter.readU32(result.patched, mod0 + 8)))
                let bssEnd = Int64(mod0) + Int64(Int32(bitPattern: NSORewriter.readU32(result.patched, mod0 + 12)))
                func address(_ value: Int64) -> String {
                    (value < 0 ? "-0x" : "0x") + String(value.magnitude, radix: 16)
                }
                geometry += " MOD0=0x\(String(mod0, radix: 16)) INITIALIZED_END=\(address(initializedEnd)) BSS_END=\(address(bssEnd))"
            }
        }
        var lines = ["geometry: " + geometry]
        if let buildID = fields["BUILD_ID"], KingX18Safety.requiresQuarantine(buildID: buildID) {
            lines.insert("diagnostic-only export: " + KingX18Safety.refusal, at: 0)
        }
        for site in result.outstanding {
            let samples = site.firstOffsets.prefix(8).map { offset -> String in
                var sample = "0x" + String(offset, radix: 16)
                if result.patched.count >= 4, offset <= UInt64(result.patched.count - 4) {
                    sample += ":0x" + String(NSORewriter.readU32(result.patched, Int(offset)), radix: 16)
                }
                return sample
            }.joined(separator: ", ")
            lines.append("unhandled \(site.kind): count=\(site.count), offset:word=[\(samples)]. \(site.why)")
        }
        return lines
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
                result = try NSORewriter.rewriteForNxNative(module: module, name: name)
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
            for (suffix, contents) in result.sidecars {
                try Data(contents.utf8).write(to: staging.appendingPathComponent("\(name).\(suffix)"))
            }
            summaries.append(Summary(name: name, frontPatch: result.patchOffset < 0,
                                     storedBytes: result.patched.count, gateCount: gates,
                                     outstandingSites: result.outstanding.reduce(0) { $0 + $1.count },
                                     diagnostics: diagnosticLines(for: result)))
        }
        if isCancelled() { throw CancellationError() }
        try fm.moveItem(at: staging, to: destination)
        return summaries
    }
}
