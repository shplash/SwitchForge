import Foundation

/// The user's `prod.keys`, in memory only, for the length of one operation.
///
/// The values never leave this type: no description, no logging, no `Codable`.
/// `KeyFileSummary` is what gets persisted, and it holds names only.
struct KeySet {

    enum Error: LocalizedError {
        case missingHeaderKey
        case missing(String)
        case malformed(String)

        var errorDescription: String? {
            switch self {
            case .missingHeaderKey:
                return "This key file has no header_key, which is needed to read any NCA header."
            case .missing(let name):
                return "This key file has no \(name)."
            case .malformed(let name):
                return "\(name) is not 32 hex characters (16 bytes) as a key must be."
            }
        }
    }

    private var keys: [String: [UInt8]]

    /// Reads a `prod.keys` file. Every value is validated as hex here, so a
    /// malformed file fails at import rather than deep inside a build.
    static func load(url: URL) throws -> KeySet {
        let text = try String(contentsOf: url, encoding: .utf8)
        return try parse(text)
    }

    static func parse(_ text: String) throws -> KeySet {
        var keys: [String: [UInt8]] = [:]
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = String(rawLine).trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#"), !line.hasPrefix(";") else { continue }
            guard let eq = line.firstIndex(of: "=") else { continue }
            let name = String(line[line.startIndex..<eq]).trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, !value.isEmpty else { continue }
            if let bytes = hexBytes(value) { keys[name] = bytes }
        }
        return KeySet(keys: keys)
    }

    private static func hexBytes(_ s: String) -> [UInt8]? {
        let clean = s.trimmingCharacters(in: .whitespaces)
        guard clean.count % 2 == 0 else { return nil }
        var out = [UInt8]()
        out.reserveCapacity(clean.count / 2)
        var i = clean.startIndex
        while i < clean.endIndex {
            let next = clean.index(i, offsetBy: 2)
            guard let b = UInt8(clean[i..<next], radix: 16) else { return nil }
            out.append(b)
            i = next
        }
        return out.isEmpty ? nil : out
    }

    var names: [String] { Array(keys.keys) }
    var isEmpty: Bool { keys.isEmpty }

    func key(_ name: String) -> [UInt8]? { keys[name] }

    /// The `header_key`, without which no NCA header can be read at all.
    func headerKey() throws -> [UInt8] {
        guard let k = keys["header_key"] else { throw Error.missingHeaderKey }
        guard k.count == 32 else { throw Error.malformed("header_key") }
        return k
    }

    /// The `key_area_key_<area>_<rev>` an NCA's key area is encrypted with.
    ///
    /// The revision comes from the NCA header's key generation, where 0 and 1
    /// are both revision 0 (switchbrew, NCA § Header; and LibHac's
    /// `Math.Max(KeyGeneration - 1, 0)`, which `nx_extract` uses).
    func keyAreaKey(area: Int, revision: Int) -> [UInt8]? {
        let areaName: String
        switch area {
        case 0: areaName = "application"
        case 1: areaName = "ocean"
        case 2: areaName = "system"
        default: areaName = String(area)
        }
        return keys[String(format: "key_area_key_%@_%02x", areaName, revision)]
    }

    /// Whether the file carries the keys a given master key revision needs.
    /// Used to report *which* key is missing without touching a value.
    func hasKeyAreaKey(area: Int, revision: Int) -> Bool {
        keyAreaKey(area: area, revision: revision) != nil
    }

    /// The highest master key revision the file holds, as `0xNN`.
    var highestMasterKeyRevision: Int? {
        keys.keys.compactMap { name -> Int? in
            guard name.hasPrefix("master_key_") else { return nil }
            return Int(name.dropFirst("master_key_".count), radix: 16)
        }.max()
    }
}

extension KeySet: CustomStringConvertible, CustomDebugStringConvertible {
    /// Deliberately says nothing about the keys themselves: a `KeySet` that
    /// lands in a log or a crash report must not leak a single value.
    var description: String { "KeySet(\(keys.count) keys)" }
    var debugDescription: String { description }
}
