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
        var header: NCAHeader?
        var headerError: String?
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
    var members: [Member]
    var tickets: Int
    var ticketFiles: [TicketFile]
    var certificates: Int
    var other: Int

    /// NCAs whose headers decrypted, so their content type is known.
    var ncas: [Member] { members.filter { $0.header != nil } }
    var undecryptedNCAs: [Member] { members.filter { $0.header == nil && $0.name.lowercased().hasSuffix(".nca") } }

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
    func missingKeys(in keys: KeySet) -> [String] {
        var missing = Set<String>()
        for nca in ncas {
            guard let h = nca.header else { continue }
            let areaName = ["application", "ocean", "system"][min(Int(h.keyAreaEncryptionKeyIndex), 2)]
            if !h.hasRightsId {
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
        var parts = [container, "\(members.count) member\(members.count == 1 ? "" : "s")"]
        if !ncas.isEmpty {
            let byType = Dictionary(grouping: ncas) { $0.header!.contentType.label }
            let counts = byType.keys.sorted().map { "\(byType[$0]!.count) \($0)" }
            parts.append("\(ncas.count) NCA (\(counts.joined(separator: ", ")))")
        }
        if !undecryptedNCAs.isEmpty { parts.append("\(undecryptedNCAs.count) NCA not decrypted") }
        if tickets > 0 { parts.append("\(tickets) ticket") }
        if certificates > 0 { parts.append("\(certificates) certificate") }
        if other > 0 { parts.append("\(other) other") }
        return parts.joined(separator: " · ")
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
    /// structure, member list), but the NCA headers cannot be decrypted and the
    /// scan says so instead of pretending the package was understood.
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
        do { pfs0 = try PFS0.read(reader: reader.reader()) }
        catch { throw Error.unreadable(error.localizedDescription) }

        var headerKey: [UInt8]?
        var keyProblem: String?
        if let keys {
            do { headerKey = try keys.headerKey() }
            catch { keyProblem = error.localizedDescription }
        } else {
            keyProblem = "No keys were supplied, so no NCA header can be read."
        }

        var members: [PackageScan.Member] = []
        var tickets = 0, certs = 0, other = 0
        var ticketFiles: [PackageScan.TicketFile] = []

        for entry in pfs0.entries {
            let lower = entry.name.lowercased()
            if lower.hasSuffix(".tik") {
                tickets += 1
                ticketFiles.append(
                    PackageScan.TicketFile(name: entry.name, absoluteOffset: entry.absoluteOffset, size: entry.size)
                )
                continue
            }
            if lower.hasSuffix(".cert") { certs += 1; continue }
            guard lower.hasSuffix(".nca") else { other += 1; continue }

            var header: NCAHeader?
            var headerError: String?
            if let headerKey {
                do {
                    header = try NCAHeader.read(reader: reader, offset: entry.absoluteOffset, headerKey: headerKey)
                } catch {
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
                    header: header,
                    headerError: headerError
                )
            )
        }

        return PackageScan(
            path: path,
            container: "PFS0",
            members: members,
            tickets: tickets,
            ticketFiles: ticketFiles,
            certificates: certs,
            other: other
        )
    }
}
