import Foundation
#if canImport(SFX18Producer)
import SFX18Producer
#endif

enum X18Producer {
    enum Failure: LocalizedError {
        case invalidInput(String)
        case native(String)
        case invalidOutput(String)

        var errorDescription: String? {
            switch self {
            case .invalidInput(let message), .native(let message), .invalidOutput(let message): return message
            }
        }
    }

    static func input(_ module: NSO.Module) throws -> [UInt8] {
        let segments = module.header.segments
        guard segments.count == 3, segments[0].memoryOffset == 0,
              module.header.moduleID.count == 32, module.image.count >= 8,
              UInt64(module.image.count) <= NSO.maxLoadedBytes - 0x100,
              segments[2].memoryEnd == UInt64(module.image.count) else {
            throw Failure.invalidInput("The native producer requires a bounded decoded NSO image.")
        }
        var previous: UInt64 = 0
        var file = [UInt8](repeating: 0, count: 0x100)
        file.replaceSubrange(0..<4, with: Array("NSO0".utf8))
        for (index, segment) in segments.enumerated() {
            guard segment.memoryOffset % NSO.pageSize == 0,
                  UInt64(segment.memoryOffset) >= previous,
                  segment.memoryEnd <= UInt64(module.image.count) else {
                throw Failure.invalidInput("The native producer received overlapping or unbounded NSO segments.")
            }
            previous = segment.memoryEnd
            let at = 0x10 + index * 0x10
            NSORewriter.writeU32(&file, at, segment.memoryOffset + 0x100)
            NSORewriter.writeU32(&file, at + 4, segment.memoryOffset)
            NSORewriter.writeU32(&file, at + 8, segment.size)
            NSORewriter.writeU32(&file, 0x60 + index * 4, segment.size)
        }
        NSORewriter.writeU32(&file, 0x3C, module.header.bssSize)
        file.replaceSubrange(0x40..<0x60, with: module.header.moduleID)
        file.append(contentsOf: module.image)
        return file
    }

    static func rewrite(module: NSO.Module, name: String) throws -> NSORewriter.NxNativeResult {
        guard sf_x18_abi_version() == 1 else { throw Failure.native("The native x18 producer ABI does not match this app.") }
        let file = try input(module)
        var result = SFX18Result()
        defer { sf_x18_free(&result) }
        let status = file.withUnsafeBufferPointer { bytes in
            name.withCString { sf_x18_rewrite(bytes.baseAddress, bytes.count, $0, &result) }
        }
        func bytes(_ pointer: UnsafeMutablePointer<UInt8>?, _ count: Int) throws -> [UInt8] {
            guard count >= 0, UInt64(count) <= NSO.maxLoadedBytes, count == 0 || pointer != nil else {
                throw Failure.invalidOutput("The native producer returned an invalid buffer.")
            }
            guard let pointer else { return [] }
            return Array(UnsafeBufferPointer(start: pointer, count: count))
        }
        func text(_ pointer: UnsafeMutablePointer<UInt8>?, _ count: Int) throws -> String {
            guard let value = String(bytes: try bytes(pointer, count), encoding: .utf8) else {
                throw Failure.invalidOutput("The native producer returned non-UTF-8 metadata.")
            }
            return value
        }
        guard status == 0 else {
            let message = try text(result.error, result.error_len)
            throw Failure.native("Native x18 rewrite failed (\(status)): \(message)")
        }
        var patched = try bytes(result.patched, result.patched_len)
        let fixups = try text(result.fixups, result.fixups_len)
        var gates = try text(result.gates, result.gates_len)
        var fields: [String: Int64] = [:]
        var metadata: [String: String] = [:]
        for line in fixups.split(separator: "\n") where !line.allSatisfy(\.isWhitespace) {
            guard line.hasPrefix("#") else { throw Failure.invalidOutput("The native producer returned a non-header fixup row.") }
            let values = line.dropFirst().split(whereSeparator: \.isWhitespace)
            guard values.count == 2 else { throw Failure.invalidOutput("The native producer returned a malformed fixup row.") }
            let key = String(values[0]), value = String(values[1])
            guard metadata.updateValue(value, forKey: key) == nil else {
                throw Failure.invalidOutput("Duplicate producer field \(key).")
            }
            let negative = value.hasPrefix("-")
            let digits = negative ? String(value.dropFirst()) : value
            if digits.hasPrefix("0x"), let number = Int64(digits.dropFirst(2), radix: 16) {
                fields[key] = negative ? -number : number
            } else if key.hasSuffix("_IDX"), let number = Int64(value) {
                fields[key] = number
            }
        }
        guard metadata["BUILD_ID"] == module.header.buildID, let patch = fields["PATCH_OFF"] else {
            throw Failure.invalidOutput("The native producer output is missing the original build ID or patch offset.")
        }
        let storedOffset: Int64? = patch < 0 ? fields["FILE_IMAGE_LEN"] : patch
        guard let fileOffset = storedOffset, fileOffset >= 0, fileOffset <= Int64(patched.count),
              let keyPage = fields["KEY_PAGE_OFF"], keyPage >= 0 else {
            throw Failure.invalidOutput("The native producer output is missing bounded geometry or the original build ID.")
        }
        var sidecars = [
            "sites.tsv": try text(result.sites, result.sites_len),
            "cuts.tsv": try text(result.cuts, result.cuts_len),
            "changed.tsv": try text(result.changed, result.changed_len),
            "obs.tsv": try text(result.obs, result.obs_len),
            "match.tsv": try text(result.match_tsv, result.match_tsv_len),
            "build_src.sha256": try text(result.build_src, result.build_src_len),
            "producer.log": try text(result.log, result.log_len)
        ]
        if module.header.buildID == "0023a1b06130cd795f7bc4613772af0a" {
            guard patch >= 0, fields["BACK_OFF"] == nil,
                  module.image.count >= 0x13BB74, patched.count >= 0x13BB74,
                  ["K18", "KTLS", "KTLR", "KGATE"].enumerated().allSatisfy({
                      fields["KEY_\($0.element)_IDX"] == Int64($0.offset)
                  }) else {
                throw Failure.invalidOutput("The preserved King CTR diagnostic requires a single trailing SDK patch and the original thread-slot ABI.")
            }
            let words = (0..<4).map { NSORewriter.readU32(module.image, 0x13BB64 + $0 * 4) }
            guard NSORewriter.readU32(patched, 0x13BB64) == 0xD2A0_0089 else {
                throw Failure.invalidOutput("The native SDK CTR rewrite does not match the pinned producer.")
            }
            var stubs = NxNativeStubs(patchOffset: patch + Int64(patched.count) - fileOffset,
                                     keyPage: keyPage, capacity: 0x4000)
            guard let branch = try stubs.rewrite(words[0], at: 0x13BB64) else {
                throw Failure.invalidOutput("The isolated King CTR source could not be preserved.")
            }
            NSORewriter.writeU32(&patched, 0x13BB64, branch)
            try stubs.appendKingCTRProbe(words: words, at: 0x13BB64)
            patched.append(contentsOf: stubs.bytes)
            gates += stubs.gateTable
            sidecars["producer.log", default: ""] += "Preserved isolated King CTR diagnostic thunk appended.\n"
        }
        let padded = try NSORewriter.roundUp(UInt64(patched.count), 0x4000)
        guard padded <= NSO.maxLoadedBytes else { throw NSORewriter.Error.patchTooLarge }
        patched.append(contentsOf: repeatElement(0, count: Int(padded) - patched.count))
        return NSORewriter.NxNativeResult(patched: patched, fixups: fixups, gates: gates,
            patchOffset: patch, patchFileOffset: UInt64(fileOffset), outstanding: [], sidecars: sidecars)
    }
}
