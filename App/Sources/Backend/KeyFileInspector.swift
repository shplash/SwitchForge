import Foundation

/// A user's own `prod.keys`, summarised. The key values are never kept, never
/// logged and never copied anywhere: only which key names are present, so the
/// app can tell a user their file predates their game without echoing secrets.
struct KeyFileSummary: Codable, Equatable {
    var fileName: String
    var importedAt = Date()
    var keyNames: [String]
    var notes: [String]

    var keyCount: Int { keyNames.count }

    /// The highest master key generation the file carries, which is what
    /// decides whether a given game can be decrypted at all.
    var highestMasterKey: Int? {
        keyNames.compactMap { name -> Int? in
            guard name.hasPrefix("master_key_") else { return nil }
            return Int(name.dropFirst("master_key_".count), radix: 16)
        }.max()
    }

    /// Every key name we expect a complete file to have, for the "what is
    /// missing" list. These are names only; no values are involved.
    static let expectedNames: [String] = [
        "header_key", "key_area_key_application_00", "key_area_key_application_0c"
    ]
}

enum KeyFileInspector {

    enum Failure: LocalizedError {
        case unreadable(String)
        case noKeys

        var errorDescription: String? {
            switch self {
            case .unreadable(let reason): return "The key file could not be read: \(reason)"
            case .noKeys: return "No `name = value` key lines were found, so this is not a prod.keys file."
            }
        }
    }

    /// Reads only the left-hand side of each line. A line's value is read into
    /// memory as part of the file and immediately dropped; it is never stored.
    static func inspect(url: URL) throws -> KeyFileSummary {
        let text: String
        do {
            text = try String(contentsOf: url, encoding: .utf8)
        } catch {
            throw Failure.unreadable(error.localizedDescription)
        }

        var names: [String] = []
        var notes: [String] = []

        for rawLine in text.split(whereSeparator: \.isNewline) {
            // `split` yields Substrings; trimmingCharacters is a String method,
            // so each line is copied before it is cleaned.
            let line = String(rawLine).trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#"), !line.hasPrefix(";") else { continue }
            guard let separator = line.firstIndex(of: "=") else { continue }
            let name = String(line[line.startIndex..<separator]).trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { continue }
            names.append(name)
        }

        guard !names.isEmpty else { throw Failure.noKeys }

        if let highest = names.compactMap({ name -> Int? in
            guard name.hasPrefix("master_key_") else { return nil }
            return Int(name.dropFirst("master_key_".count), radix: 16)
        }).max() {
            notes.append("Highest master key: \(String(format: "%02X", highest)).")
        } else {
            notes.append("No master_key_XX entries: most games cannot be decrypted with this file.")
        }

        for expected in KeyFileSummary.expectedNames where !names.contains(expected) {
            notes.append("Missing \(expected).")
        }

        notes.append("Values are not stored, logged or exported by this app.")

        return KeyFileSummary(
            fileName: url.lastPathComponent,
            keyNames: names.sorted(),
            notes: notes
        )
    }
}
