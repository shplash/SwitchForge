import Foundation

/// What a package turned out to be, after actually reading its contents.
///
/// This is the distinction the app previously failed to make: a recognised
/// header is not a validated package, and parsed key names are not keys that
/// work. Every field here was produced by reading real bytes.
struct PackageScan {

    struct Member {
        var name: String
        var size: UInt64
        /// Where the member starts in the container, so a later stage can read it
        /// without parsing the container again.
        var absoluteOffset: UInt64
        /// Why this entry's declared range does not fit in the container, or nil
        /// when it does. An entry with a problem is never read.
        var boundsProblem: String?
        var header: NCAHeader?
        var headerError: String?
        /// Whether a header decryption was actually attempted on this entry.
        ///
        /// Attempted is not the same as succeeded. The attempt is made on every
        /// entry long enough to hold a header, whatever it is called: an NCA is
        /// identified by decrypting to `NCA3`, never by its file name.
        var attempted: Bool
    }

    /// A ticket member, kept with its offset: a rights-ID NCA's title key comes
    /// from the ticket in the same container.
    struct TicketFile {
        var name: String
        var absoluteOffset: UInt64
        var size: UInt64
    }

    var path: String
    var container: String            // "PFS0", "XCI", …
    /// Every entry the container lists, in order, whether or not it could be read.
    var members: [Member]
    var ticketFiles: [TicketFile]

    // MARK: - What the scan found

    /// NCAs whose headers decrypted, so their content type is known.
    var ncas: [Member] { members.filter { $0.header != nil } }

    /// Entries whose name suggests an NCA and whose header did not come out, for
    /// any reason: a failed decryption, a length too short to hold a header, or a
    /// range outside the container.
    ///
    /// The suffix is a reporting heuristic only — nothing is *decided* by it. A
    /// candidate named without it that failed still appears in `failedCandidates`.
    var undecryptedNCAs: [Member] {
        members.filter {
            $0.header == nil && $0.headerError != nil && $0.name.lowercased().hasSuffix(".nca")
        }
    }

    /// Every entry a header decryption was tried on that did not produce an NCA.
    var failedCandidates: [Member] { members.filter { $0.attempted && $0.header == nil } }

    /// Entries that were never read at all because they are too short to hold a
    /// header. A bounds problem is reported separately: it is a different fault.
    var skipped: [Member] {
        members.filter {
            !$0.attempted && $0.header == nil && $0.headerError != nil && $0.boundsProblem == nil
        }
    }

    /// Entries whose declared range does not lie inside the container.
    var invalidBounds: [Member] { members.filter { $0.boundsProblem != nil } }

    /// Entries long enough to hold an NCA header, so a decryption was attempted.
    var candidates: [Member] { members.filter { $0.attempted } }

    var tickets: Int { members.filter { isTicket($0) }.count }
    var certificates: Int { members.filter { isCertificate($0) }.count }
    var other: Int {
        members.filter { !isTicket($0) && !isCertificate($0) && !looksLikeNCA($0) }.count
    }

    private func looksLikeNCA(_ m: Member) -> Bool {
        m.header != nil || m.name.lowercased().hasSuffix(".nca")
    }
    private func isTicket(_ m: Member) -> Bool { m.name.lowercased().hasSuffix(".tik") }
    private func isCertificate(_ m: Member) -> Bool { m.name.lowercased().hasSuffix(".cert") }

    var programNCA: Member? { ncas.first { $0.header?.contentType == .program } }
    var metaNCAs: [Member] { ncas.filter { $0.header?.contentType == .meta } }
    var controlNCA: Member? { ncas.first { $0.header?.contentType == .control } }

    /// The application's title ID, from its Program NCA.
    var titleID: UInt64? { programNCA?.header?.programId }

    /// The newest master key revision any NCA here needs.
    var newestKeyRevision: Int? {
        ncas.compactMap { $0.header?.masterKeyRevision }.max()
    }

    /// Which key names the decrypted headers say are needed, and whether the
    /// key set has them. Names only: no value is ever compared or printed.
    ///
    /// **The two kinds of NCA need different keys, and only one was being checked.**
    /// An NCA without a rights ID is decrypted with a key area key: entries 0+1 for
    /// AES-XTS or entry 2 for AES-CTR, under `key_area_key_<area>_<rev>`. An NCA
    /// **with** a rights ID does not read the key area for its section key at all —
    /// its section key is the title key from the ticket, and the ticket holds that key
    /// encrypted with `titlekek_<rev>`. So checking only `key_area_key_*` on a retail
    /// rights-ID NCA reported a healthy key file while the title key could not be
    /// derived, and the build then failed later for a reason that looked like a bad
    /// dump.
    func missingKeys(in keys: KeySet) -> [String] {
        var missing = Set<String>()
        for nca in ncas {
            guard let h = nca.header else { continue }
            if h.hasRightsId {
                // The revision hactool uses is the NCA's own crypto revision. This
                // project also tries the ticket's revision as a second candidate,
                // because the two are not required to agree — but the NCA's is the one
                // that has to be present for the common case, so it is what is reported.
                if !keys.hasTitlekek(revision: h.masterKeyRevision) {
                    missing.insert(String(format: "titlekek_%02x", h.masterKeyRevision))
                }
                // Without a ticket nothing can turn that key into this title's key.
                // Reported as the input it is rather than as a key name, the way the
                // extractors already do.
                if ticketFiles.isEmpty {
                    let rights = h.rightsId.map { String(format: "%02x", $0) }.joined()
                    missing.insert("a ticket carrying rights ID \(rights)")
                }
            } else {
                let areaName = ["application", "ocean", "system"][min(Int(h.keyAreaEncryptionKeyIndex), 2)]
                let name = String(format: "key_area_key_%@_%02x", areaName, h.masterKeyRevision)
                if !keys.hasKeyAreaKey(area: Int(h.keyAreaEncryptionKeyIndex), revision: h.masterKeyRevision) {
                    missing.insert(name)
                }
            }
        }
        return missing.sorted()
    }

    /// A one-line census, for the log and the stage note.
    var summary: String {
        var parts = [container, "\(members.count) entr\(members.count == 1 ? "y" : "ies")"]
        if !ncas.isEmpty {
            let byType = Dictionary(grouping: ncas) { $0.header!.contentType.label }
            let counts = byType.keys.sorted().map { "\(byType[$0]!.count) \($0)" }
            parts.append("\(ncas.count) NCA (\(counts.joined(separator: ", ")))")
        }
        if !undecryptedNCAs.isEmpty { parts.append("\(undecryptedNCAs.count) NCA not decrypted") }
        if !invalidBounds.isEmpty { parts.append("\(invalidBounds.count) outside the container") }
        if tickets > 0 { parts.append("\(tickets) ticket") }
        if certificates > 0 { parts.append("\(certificates) certificate") }
        if other > 0 { parts.append("\(other) other") }
        return parts.joined(separator: " · ")
    }

    /// The totals, in the terms the import stage reports them: how many entries the
    /// container listed, how many of those actually lie inside it, how many were
    /// long enough to be tried, how many headers came out, and which member was the
    /// Program NCA.
    ///
    /// "Attempted" is not "decrypted", and neither is "validated": this line keeps
    /// the three apart.
    var census: String {
        let inside = members.filter { $0.boundsProblem == nil }.count
        return "\(members.count) entr\(members.count == 1 ? "y" : "ies"), \(inside) inside the container, "
            + "\(candidates.count) candidate\(candidates.count == 1 ? "" : "s") of at least 0xC00 bytes, "
            + "\(ncas.count) header\(ncas.count == 1 ? "" : "s") decrypted"
            + (programNCA.map { "; Program NCA \($0.name)" } ?? "; no Program NCA")
    }

    /// The per-candidate account, one line each.
    ///
    /// Every entry that was inspected appears, with what happened to it: how long
    /// it claims to be, where it sits, and whether a header came out. Nothing here
    /// is a key, a title key or decrypted content — only offsets, lengths and the
    /// content type a header reported.
    var diagnostic: String {
        var lines: [String] = [census]
        for m in members {
            let where_ = "at 0x\(String(m.absoluteOffset, radix: 16)), \(m.size) bytes"
            if let problem = m.boundsProblem {
                lines.append("  \(m.name): \(where_) — not read: \(problem)")
            } else if let h = m.header {
                lines.append(
                    "  \(m.name): \(where_) — \(h.magic), \(h.contentType.label), "
                        + "master key rev \(String(format: "%02x", h.masterKeyRevision)), "
                        + "title \(String(format: "%016llx", h.programId))"
                )
            } else if m.attempted {
                lines.append("  \(m.name): \(where_) — no NCA header: \(m.headerError ?? "unknown reason")")
            }
            // Entries that were not candidates and have no problem are left out:
            // a ticket or a certificate is not a failed NCA read.
        }
        return lines.joined(separator: "\n")
    }
}

enum PackageScanner {

    enum Error: LocalizedError {
        case unreadable(String)
        case unsupported(String)

        var errorDescription: String? {
            switch self {
            case .unreadable(let why): return "The package could not be read: \(why)"
            case .unsupported(let why): return why
            }
        }
    }

    /// Opens a package and reads its members and NCA headers.
    ///
    /// Keys are optional: without them the container is still validated (PFS0
    /// structure, member list, every entry's bounds), but the NCA headers cannot
    /// be decrypted and the scan says so instead of pretending the package was
    /// understood.
    static func scan(url: URL, keys: KeySet?) throws -> PackageScan {
        let reader: FileRangeReader
        do { reader = try FileRangeReader(url: url) }
        catch { throw Error.unreadable(error.localizedDescription) }
        defer { reader.close() }

        let head = try reader.read(0, 0x400)
        guard head.count >= 0x10 else { throw Error.unreadable("the file is shorter than a container header") }

        if head[0] == 0x50, head[1] == 0x46, head[2] == 0x53, head[3] == 0x30 {
            return try scanPFS0(reader: reader, path: url.lastPathComponent, keys: keys)
        }

        if head.count >= 0x104, head[0x100] == 0x48, head[0x101] == 0x45,
           head[0x102] == 0x41, head[0x103] == 0x44 {
            throw Error.unsupported(
                "This is an XCI game card image. Reading one means following its root HFS0 "
                    + "partition to the secure partition and reading NCAs from there; that is the "
                    + "next step for this scanner, and it is not done yet. Export the game as an "
                    + "NSP, or wait for XCI support."
            )
        }

        let magic = head.prefix(4).map { String(format: "%02X", $0) }.joined(separator: " ")
        throw Error.unsupported("Unrecognised container header (\(magic)).")
    }

    private static func scanPFS0(reader: FileRangeReader, path: String, keys: KeySet?) throws -> PackageScan {
        let pfs0: PFS0
        do {
            // The file's own length is the limit every entry is checked against.
            pfs0 = try PFS0.read(reader: reader.reader(), fileSize: reader.size)
        } catch { throw Error.unreadable(error.localizedDescription) }

        var headerKey: [UInt8]?
        var keyProblem: String?
        if let keys {
            do { headerKey = try keys.headerKey() }
            catch { keyProblem = error.localizedDescription }
        } else {
            keyProblem = "No keys were supplied, so no NCA header can be read."
        }

        var members: [PackageScan.Member] = []
        var ticketFiles: [PackageScan.TicketFile] = []

        for entry in pfs0.entries {
            let lower = entry.name.lowercased()
            if lower.hasSuffix(".tik") {
                ticketFiles.append(
                    PackageScan.TicketFile(name: entry.name, absoluteOffset: entry.absoluteOffset, size: entry.size)
                )
            }

            var attempted = false
            var header: NCAHeader?
            var headerError: String?

            if let problem = entry.boundsProblem {
                // Never read: the entry claims bytes the container does not have.
                headerError = problem
            } else if entry.size < 0xC00 {
                // Too short to hold a header, so it cannot be an NCA. Only worth
                // saying out loud for a file that claims to be one.
                if lower.hasSuffix(".nca") {
                    headerError = "it is \(entry.size) bytes, shorter than an NCA header (0xC00)"
                }
            } else if let headerKey {
                attempted = true
                do {
                    header = try NCAHeader.read(
                        reader: reader,
                        offset: entry.absoluteOffset,
                        headerKey: headerKey,
                        declaredSize: entry.size
                    )
                } catch {
                    // One candidate failing must not stop the others: the loop goes
                    // on and the Program NCA is found by its content type, not by
                    // its position.
                    headerError = error.localizedDescription
                }
            } else {
                headerError = keyProblem
            }

            members.append(
                PackageScan.Member(
                    name: entry.name,
                    size: entry.size,
                    absoluteOffset: entry.absoluteOffset,
                    boundsProblem: entry.boundsProblem,
                    header: header,
                    headerError: headerError,
                    attempted: attempted
                )
            )
        }

        return PackageScan(
            path: path,
            container: "PFS0",
            members: members,
            ticketFiles: ticketFiles
        )
    }
}
