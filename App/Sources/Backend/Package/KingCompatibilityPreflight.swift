import Foundation
import CryptoKit

struct ApplicationCNMT {
    struct ProgramContent {
        var hash: [UInt8]
        var contentID: [UInt8]
        var size: UInt64
        var idOffset: UInt8
    }

    var titleID: UInt64
    var version: UInt32
    var programs: [ProgramContent]

    enum Error: LocalizedError {
        case invalid(String)

        var errorDescription: String? {
            switch self {
            case .invalid(let reason): return "The application CNMT cannot be verified: \(reason)."
            }
        }
    }

    static func read(_ bytes: [UInt8]) throws -> ApplicationCNMT {
        guard bytes.count >= 0x20, bytes.count <= 1024 * 1024 else {
            throw Error.invalid("its length is outside the bounded CNMT reader")
        }
        guard bytes[0xC] == 0x80, bytes[0xD] == 0 else {
            throw Error.invalid("only NX Application metadata (type 0x80) is supported")
        }
        let extendedSize = Int(bytes[0xE]) | Int(bytes[0xF]) << 8
        let contentCount = Int(bytes[0x10]) | Int(bytes[0x11]) << 8
        let metaCount = Int(bytes[0x12]) | Int(bytes[0x13]) << 8
        guard extendedSize == 0x10, contentCount > 0 else {
            throw Error.invalid("the Application extended header or content count is invalid")
        }
        let contentStart = 0x20 + extendedSize
        let digestStart = contentStart + contentCount * 0x38 + metaCount * 0x10
        guard digestStart + 0x20 == bytes.count else {
            throw Error.invalid("its content records, metadata records and digest do not fit exactly")
        }
        var programs: [ProgramContent] = []
        for index in 0..<contentCount {
            let start = contentStart + index * 0x38
            guard bytes[start + 0x36] == 1 else { continue }
            let size = UInt64(PFS0.readU32(bytes, start + 0x30))
                | UInt64(bytes[start + 0x34]) << 32
                | UInt64(bytes[start + 0x35]) << 40
            let hash = Array(bytes[start..<(start + 0x20)])
            guard size >= 0xC00, hash.contains(where: { $0 != 0 }) else {
                throw Error.invalid("a Program content record has no usable size or hash")
            }
            programs.append(ProgramContent(
                hash: hash, contentID: Array(bytes[(start + 0x20)..<(start + 0x30)]),
                size: size, idOffset: bytes[start + 0x37]
            ))
        }
        guard !programs.isEmpty else { throw Error.invalid("it contains no Program content record") }
        return ApplicationCNMT(titleID: PFS0.readU64(bytes, 0), version: PFS0.readU32(bytes, 8), programs: programs)
    }
}

enum KingCompatibilityPreflight {
    static let supportedBuildID = "ab62fe8edd07a6a293f885d54359e559"
    static let moduleName = "subsdk1"
    static let metaSectionLimit = 16 * 1024 * 1024
    static let totalMetaLimit: UInt64 = 64 * 1024 * 1024

    struct Identity {
        var container: String
        var programMember: String
        var titleID: UInt64
        var applicationVersion: UInt32

        var summary: String {
            "\(container), title \(String(format: "%016llx", titleID)), Program \(programMember), "
                + "application CNMT version \(applicationVersion)"
        }
    }

    struct Result {
        var identity: Identity
        var buildID: String

        var summary: String { "\(identity.summary), \(KingCompatibilityPreflight.moduleName) build ID \(buildID)" }
    }

    struct Refusal: LocalizedError {
        var reason: String
        var errorDescription: String? { reason }
    }

    static func validateContainer(url: URL, scan: PackageScan? = nil) throws {
        let kind = url.pathExtension.lowercased()
        let compressedMember = scan?.members.contains { ($0.name as NSString).pathExtension.lowercased() == "ncz" } ?? false
        guard kind != "nsz", kind != "xcz", !compressedMember else {
            let format = compressedMember ? "NSZ/XCZ (NCZ members)" : kind.uppercased()
            throw Refusal(reason: "\(url.lastPathComponent): \(format) compressed containers are unsupported. "
                + "Export an uncompressed NSP; application version unknown/cannot verify and no module build was checked.")
        }
    }

    static func readIdentity(
        package: URL, scan: PackageScan, member: PackageScan.Member, keys: KeySet,
        isCancelled: () -> Bool = { false }
    ) throws -> Identity {
        try validateContainer(url: package, scan: scan)
        let title = member.header.map { String(format: "%016llx", $0.programId) } ?? "unknown"
        let context = "\(package.lastPathComponent), title \(title), Program \(member.name)"
        do {
            guard scan.container == "PFS0", let header = member.header,
                  header.magic == "NCA3", header.contentType == .program else {
                throw Refusal(reason: "the selected container or Program NCA header is unsupported or unreadable")
            }
            let reader = try FileRangeReader(url: package)
            defer { reader.close() }
            try validateMember(member, reader: reader)
            guard header.programId != 0 else { throw Refusal(reason: "the selected Program title ID is unknown") }
            let metas = scan.metaNCAs.filter { $0.header?.programId == header.programId }
            guard !metas.isEmpty, metas.count <= 32 else {
                throw Refusal(reason: "no bounded set of Meta NCAs matches the selected Program title")
            }
            var metadata: [ApplicationCNMT] = []
            var total: UInt64 = 0
            var cnmtCount = 0
            for meta in metas {
                if isCancelled() { throw Refusal(reason: "preflight was cancelled") }
                try validateMember(meta, reader: reader)
                guard let metaHeader = meta.header, metaHeader.magic == "NCA3" else {
                    throw Refusal(reason: "the selected title's Meta NCA header is unsupported")
                }
                let ticket = try matchingTicket(header: metaHeader, scan: scan, reader: reader)
                let sections = metaHeader.enabledSections
                guard !sections.isEmpty else { throw Refusal(reason: "the Meta NCA has no readable section") }
                for section in sections {
                    if isCancelled() { throw Refusal(reason: "preflight was cancelled") }
                    guard section.offset >= meta.absoluteOffset,
                          section.offset - meta.absoluteOffset <= meta.size,
                          section.length <= meta.size - (section.offset - meta.absoluteOffset),
                          section.length <= UInt64(metaSectionLimit),
                          total <= totalMetaLimit - section.length else {
                        throw Refusal(reason: "the Meta NCA section exceeds its member or the bounded preflight budget")
                    }
                    total += section.length
                    let fs = NCADecryptor.sectionHeader(decryptedHeader: metaHeader.raw, index: section.index)
                    guard fs.fsType == 1, fs.hashType == 2 else {
                        throw Refusal(reason: "the Meta NCA does not contain verifiable SHA-256 PartitionFS metadata")
                    }
                    let candidates = NCADecryptor.sectionKeyCandidates(header: metaHeader, section: fs, ticket: ticket, keys: keys)
                    let decrypted = try NCADecryptor.decryptSection(
                        reader: reader, section: section, sectionHeader: fs, candidates: candidates,
                        limit: metaSectionLimit, ncaBaseOffset: metaHeader.baseOffset
                    )
                    let verified = try NCADecryptor.verifyPFS0(in: decrypted)
                    for entry in verified.container.entries where entry.name.lowercased().hasSuffix(".cnmt") {
                        cnmtCount += 1
                        guard cnmtCount <= 64, entry.size <= 1024 * 1024 else {
                            throw Refusal(reason: "the CNMT count or length exceeds the bounded preflight budget")
                        }
                        let bytes = try NCADecryptor.bytes(of: entry, in: decrypted, pfs0Offset: verified.dataOffset)
                        let parsed = try ApplicationCNMT.read(bytes)
                        guard parsed.titleID == header.programId else {
                            throw Refusal(reason: "the CNMT title does not match its Meta and selected Program NCA headers")
                        }
                        metadata.append(parsed)
                    }
                }
            }
            guard !metadata.isEmpty else { throw Refusal(reason: "the Meta NCA contains no Application CNMT") }
            let hash = try programHash(member: member, reader: reader, isCancelled: isCancelled)
            let matches = metadata.flatMap { meta in
                meta.programs.filter { $0.size == member.size && $0.hash == hash }.map { _ in meta }
            }
            guard matches.count == 1, let selected = matches.first else {
                throw Refusal(reason: "no unique Application CNMT Program content hash and size match the actual selected NCA")
            }
            return Identity(container: package.lastPathComponent, programMember: member.name,
                            titleID: header.programId, applicationVersion: selected.version)
        } catch {
            throw Refusal(reason: "King compatibility preflight refused for \(context): "
                + "application version unknown/cannot verify. \(error.localizedDescription) No supported module build was established.")
        }
    }

    static func verify(identity: Identity, exefs: URL, extractedFiles: [String]) throws -> Result {
        guard extractedFiles.filter({ $0 == moduleName }).count == 1 else {
            throw Refusal(reason: "King compatibility preflight refused: \(identity.summary). "
                + "Exactly one selected ExeFS/\(moduleName) is required; its build ID is unknown/cannot verify. "
                + "Expected \(supportedBuildID). No RomFS extraction or rewrite is permitted.")
        }
        let header: NSO.Header
        do { header = try NSO.readHeader(url: exefs.appendingPathComponent(moduleName)) }
        catch {
            throw Refusal(reason: "King compatibility preflight refused: \(identity.summary). "
                + "\(moduleName) build ID unknown/cannot verify: \(error.localizedDescription) "
                + "Expected \(supportedBuildID). No RomFS extraction or rewrite is permitted.")
        }
        guard header.moduleID.prefix(NSO.buildIDBytes).contains(where: { $0 != 0 }) else {
            throw Refusal(reason: "King compatibility preflight refused: \(identity.summary). "
                + "\(moduleName) build ID is unknown (all zero); expected \(supportedBuildID).")
        }
        guard header.buildID == supportedBuildID else {
            throw Refusal(reason: "King compatibility preflight refused: \(identity.summary). "
                + "Incompatible \(moduleName) build ID \(header.buildID); expected \(supportedBuildID). "
                + "No numeric King version requirement was supplied; the exact module build is the compatibility pin. "
                + "No RomFS extraction or rewrite is permitted.")
        }
        return Result(identity: identity, buildID: header.buildID)
    }

    private static func validateMember(_ member: PackageScan.Member, reader: FileRangeReader) throws {
        let size = reader.size
        guard member.boundsProblem == nil, let header = member.header,
              member.absoluteOffset <= size, member.size <= size - member.absoluteOffset,
              member.size >= 0xC00, header.baseOffset == member.absoluteOffset,
              header.contentSize == member.size else {
            throw Refusal(reason: "\(member.name) is outside the container or disagrees with its NCA header size/offset")
        }
    }

    private static func matchingTicket(
        header: NCAHeader, scan: PackageScan, reader: FileRangeReader
    ) throws -> NCADecryptor.Ticket? {
        guard header.hasRightsId else { return nil }
        guard scan.ticketFiles.count <= 128 else { throw Refusal(reason: "too many tickets for bounded preflight") }
        let size = reader.size
        for entry in scan.ticketFiles {
            guard entry.absoluteOffset <= size, entry.size <= size - entry.absoluteOffset else { continue }
            let count = Int(min(entry.size, 0x1000))
            let bytes = try reader.read(entry.absoluteOffset, count)
            if let ticket = try? NCADecryptor.ticket(from: bytes, expectedRightsID: header.rightsId) {
                return ticket
            }
        }
        throw Refusal(reason: "no ticket matches the selected Meta NCA rights ID")
    }

    private static func programHash(
        member: PackageScan.Member, reader: FileRangeReader, isCancelled: () -> Bool
    ) throws -> [UInt8] {
        var hash = SHA256()
        var offset: UInt64 = 0
        while offset < member.size {
            if isCancelled() { throw Refusal(reason: "preflight was cancelled") }
            let count = Int(min(member.size - offset, 1024 * 1024))
            let bytes = try reader.read(member.absoluteOffset + offset, count)
            guard bytes.count == count else { throw Refusal(reason: "the selected Program NCA was truncated") }
            hash.update(data: Data(bytes))
            offset += UInt64(count)
        }
        return Array(hash.finalize())
    }
}
