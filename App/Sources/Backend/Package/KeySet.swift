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
    /// Names whose value was not valid hex, so nothing was stored for them.
    /// Names only: no value is kept, not even a rejected one.
    private(set) var malformedNames: [String] = []
    /// Names that appeared on more than one line. The last line wins.
    private(set) var duplicateNames: [String] = []

    /// Reads a `prod.keys` file. Values are validated as hex here, so a key that
    /// would silently decrypt to nothing is caught at import instead of deep
    /// inside a build. Names that fail are reported, not stored.
    static func load(url: URL) throws -> KeySet {
        let text = try String(contentsOf: url, encoding: .utf8)
        return try parse(text)
    }

    /// Reads a `prod.keys` body.
    ///
    /// Line endings are handled by `split(whereSeparator: \.isNewline)`, which
    /// takes CRLF as well as LF, so a file copied through a Windows tool still
    /// parses. Names are lowercased, because a key named `Header_Key` is the same
    /// key and silently missing it would look like a bad dump.
    ///
    /// A value that is not valid hex is **not** stored, and its name is recorded
    /// in `malformedNames` so the import can say which lines were rejected. It is
    /// deliberately not fatal: one stray line must not make a usable key file
    /// unusable. No value is ever recorded, only the name.
    static func parse(_ text: String) throws -> KeySet {
        var keys: [String: [UInt8]] = [:]
        var malformed: [String] = []
        var duplicates: [String] = []

        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = String(rawLine).trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#"), !line.hasPrefix(";") else { continue }
            guard let eq = line.firstIndex(of: "=") else { continue }
            let name = String(line[line.startIndex..<eq])
                .trimmingCharacters(in: .whitespaces)
                .lowercased()
            let value = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { continue }

            guard let bytes = hexBytes(value) else {
                malformed.append(name)
                continue
            }
            if keys[name] != nil { duplicates.append(name) }
            // A later line wins, which is what a tool that appends an override
            // expects.
            keys[name] = bytes
        }
        return KeySet(keys: keys, malformedNames: malformed, duplicateNames: duplicates)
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

    func key(_ name: String) -> [UInt8]? { keys[name.lowercased()] }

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

    /// The `titlekek_<rev>` that decrypts a ticket's title key.
    ///
    /// **A rights-ID NCA needs this and nothing from the key area.** Its section key
    /// is the ticket's title key, and the ticket stores that key encrypted with the
    /// title key encryption key for its revision — hactool's `titlekek` array, indexed
    /// by the NCA's crypto revision. Checking `key_area_key_*` for such an NCA reports
    /// a healthy key file while the title key cannot be derived at all.
    func titlekek(revision: Int) -> [UInt8]? {
        keys[String(format: "titlekek_%02x", revision)]
    }

    func hasTitlekek(revision: Int) -> Bool {
        titlekek(revision: revision) != nil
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
