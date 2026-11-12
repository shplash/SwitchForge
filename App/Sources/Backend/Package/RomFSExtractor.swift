import Foundation
import CryptoKit

/// Extracts a Program NCA's RomFS section: the game's data.
///
/// The order is the point, and it is the same discipline ExeFS uses:
///
///   section → IVFC master hash → every IVFC level → RomFS metadata → files → read back
///
/// Nothing is written to the output folder until the IVFC chain has passed, and
/// each file is written to a temporary name and renamed only once its bytes are
/// complete, so an interrupted run cannot leave a half-file that looks finished.
///
/// **Memory.** A RomFS section is the whole game. It is never held: `SectionReader`
/// decrypts aligned chunks on demand, and each file is streamed in bounded pieces.
/// The only thing that grows with the game is the file list and the on-disk output.
enum RomFSExtractor {

    struct Step {
        var title: String
        var detail: String
    }

    struct File {
        var path: String
        var bytes: Int
        var sha256: String
    }

    struct Result {
        var packageName: String
        var sectionIndex: Int
        var sectionBytes: UInt64
        var keyLabel: String
        var cipher: String
        var declaredEncryption: String
        var ivfcBlocksVerified: Int
        var ivfcBytesVerified: UInt64
        var files: [File]
        var totalBytes: Int
        var steps: [Step]
    }

    /// One write unit. Streaming keeps the peak memory to this plus one cipher unit.
    static let chunkSize = 1 << 20

    enum Error: LocalizedError {
        case noRomFSSection(String)
        case unsupportedHashType(UInt8)
        case noCandidateVerified(tried: [String], sectionIndex: Int)
        case writeFailed(String, String)
        case readBackMismatch(String)
        case noFiles

        var errorDescription: String? {
            switch self {
            case .noRomFSSection(let why):
                return "No RomFS section could be read from this NCA: \(why)"
            case .unsupportedHashType(let type):
                return "This RomFS section declares hash type \(type); only HierarchicalIntegrity (3), which is "
                    + "IVFC, can be verified here. Nothing was written."
            case .noCandidateVerified(let tried, let index):
                let shown = tried.prefix(6).joined(separator: "; ")
                return "Section \(index) did not decrypt: none of \(tried.count) key and cipher combination(s) "
                    + "reproduced the section's own IVFC master hash, so nothing was written. Tried \(shown)"
                    + (tried.count > 6 ? "; …" : "") + "."
            case .writeFailed(let path, let why):
                return "Writing \(path) failed: \(why)"
            case .readBackMismatch(let path):
                return "\(path) was written but reading it back did not reproduce the bytes that were read from "
                    + "the game, so the file on disk is not the file that was checked."
            case .noFiles:
                return "The RomFS lists no files, so there is nothing to extract."
            }
        }
    }

    /// Extracts `header`'s RomFS section into `output`.
    static func extract(
        package: URL,
        scan: PackageScan,
        member: PackageScan.Member,
        header: NCAHeader,
        keys: KeySet,
        output: URL
    ) throws -> Result {
        var steps: [Step] = []

        guard header.magic == "NCA3" else {
            throw Error.noRomFSSection("this NCA has a \(header.magic) header, and only NCA3 lays out its "
                + "section headers the way this reader expects")
        }

        // A rights-ID NCA's section key comes from a ticket in the same container.
        var ticket: NCADecryptor.Ticket?
        let reader = try FileRangeReader(url: package)
        defer { reader.close() }
        if header.hasRightsId {
            let rights = header.rightsId.map { String(format: "%02x", $0) }.joined()
            var problem = "this NCA has rights ID \(rights) but the package holds no ticket to match it"
            for entry in scan.ticketFiles {
                let size = Int(min(entry.size, 0x1000))
                guard size > 0, let bytes = try? reader.read(entry.absoluteOffset, size), bytes.count == size else { continue }
                do {
                    ticket = try NCADecryptor.ticket(from: bytes, expectedRightsID: header.rightsId)
                    steps.append(Step(title: "Ticket matched", detail: "\(entry.name) carries rights ID \(rights)"))
                    break
                } catch {
                    problem = error.localizedDescription
                }
            }
            if ticket == nil { throw NCADecryptor.Error.noTicket(problem) }
        }

        // hactool requires both halves of the section's own description before it
        // treats a section as RomFS: partition_type == PARTITION_ROMFS (0) and
        // fs_type == FS_TYPE_ROMFS (3), in `nca_process`. This project's
        // `SectionHeader` names those two fields `fsType` and `hashType`, which is
        // what hactool's struct calls them at +0x2 and +0x3 of the FS header; the
        // values being compared are the right ones.
        let candidates = header.enabledSections.filter { section in
            let fs = NCADecryptor.sectionHeader(decryptedHeader: header.raw, index: section.index)
            return fs.fsType == 0 && fs.hashType == 3
        }
        guard !candidates.isEmpty else {
            let described = header.enabledSections.map { section -> String in
                let fs = NCADecryptor.sectionHeader(decryptedHeader: header.raw, index: section.index)
                return "section \(section.index) is \(fs.fsTypeLabel)"
            }
            throw Error.noRomFSSection(described.isEmpty ? "this NCA has no sections" : described.joined(separator: ", "))
        }

        // Try each RomFS section, each with each plausible key, until one proves
        // itself against its own master hash.
        var tried: [String] = []
        for section in candidates {
            let fsHeader = NCADecryptor.sectionHeader(decryptedHeader: header.raw, index: section.index)
            let ivfc: IVFC
            do { ivfc = try IVFC.parse(fsHeader: Array(header.raw[(0x400 + section.index * 0x200)..<(0x600 + section.index * 0x200)])) }
            catch { throw Error.noRomFSSection(error.localizedDescription) }

            let sectionKeys = NCADecryptor.sectionKeyCandidates(
                header: header, section: fsHeader, ticket: ticket, keys: keys
            )
            if sectionKeys.isEmpty {
                let area = ["application", "ocean", "system"][min(Int(header.keyAreaEncryptionKeyIndex), 2)]
                var missing = [String(format: "key_area_key_%@_%02x", area, header.masterKeyRevision)]
                if header.hasRightsId { missing.append("a ticket carrying this title's key") }
                throw NCADecryptor.Error.missingKeys(missing)
            }

            for candidate in sectionKeys {
                let label = "\(candidate.label) with \(candidate.key.count == 32 ? "AES-XTS" : "AES-CTR")"
                tried.append(label)
                guard let sectionReader = try? SectionReader(
                    reader: reader,
                    sectionOffset: section.offset,
                    sectionLength: section.length,
                    key: candidate.key,
                    ctrValue: fsHeader.ctrValue,
                    encryptionType: fsHeader.encryptionType
                ) else { continue }

                // The master hash alone is the cheap, decisive test: it covers the
                // section's first hash table, which only the right key reproduces.
                guard (try? IVFC.verify(section: sectionReader, header: ivfc, through: 1)) != nil else { continue }

                steps.append(Step(
                    title: "Section \(section.index) identified",
                    detail: "RomFS at 0x\(String(section.offset, radix: 16)), "
                        + "\(ByteText.string(Int64(clamping: section.length))), declared \(fsHeader.encryptionLabel)"
                ))
                steps.append(Step(title: "Section decrypted", detail: "with \(candidate.label)"))
                steps.append(Step(
                    title: "IVFC master hash verified",
                    detail: "the section's first hash table matches the master hash in its FS header"
                ))

                // Proven. Now walk the whole chain before touching the disk.
                let reports = try IVFC.verify(section: sectionReader, header: ivfc)
                let blocks = reports.reduce(0) { $0 + $1.blocks }
                let bytes = reports.reduce(UInt64(0)) { $0 + $1.dataSize }
                steps.append(Step(
                    title: "IVFC levels verified",
                    detail: "\(reports.count) level(s), \(blocks) block(s), "
                        + "\(ByteText.string(Int64(clamping: bytes))), each SHA-256 matching the level above it"
                ))

                let romfsOffset = ivfc.romfsOffset
                let romfsLength = ivfc.levels[IVFC.dataLevelIndex].hashDataSize
                let entries = try RomFS.entries(
                    section: sectionReader, romfsOffset: romfsOffset, imageLength: romfsLength
                )
                guard !entries.isEmpty else { throw Error.noFiles }
                steps.append(Step(
                    title: "RomFS metadata parsed",
                    detail: "\(entries.count) file(s) at 0x\(String(romfsOffset, radix: 16)), "
                        + "\(ByteText.string(Int64(clamping: romfsLength))) of image"
                ))

                let written = try writeFiles(
                    entries: entries,
                    section: sectionReader,
                    romfsOffset: romfsOffset,
                    output: output
                )
                let total = written.reduce(0) { $0 + $1.bytes }
                steps.append(Step(
                    title: "Files written",
                    detail: "\(written.count) file(s), \(ByteText.string(Int64(total)))"
                ))

                // Read every file back. A write that silently truncated is not an
                // extraction, and this is the only way to know from inside the app.
                for file in written {
                    let data = try Data(contentsOf: output.appendingPathComponent(file.path))
                    let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                    guard digest == file.sha256 else { throw Error.readBackMismatch(file.path) }
                }
                steps.append(Step(
                    title: "Files validated",
                    detail: "every written file was read back and its SHA-256 matched the bytes read from the game"
                ))

                return Result(
                    packageName: package.lastPathComponent,
                    sectionIndex: section.index,
                    sectionBytes: section.length,
                    keyLabel: candidate.label,
                    cipher: candidate.key.count == 32 ? "AES-XTS" : "AES-CTR",
                    declaredEncryption: fsHeader.encryptionLabel,
                    ivfcBlocksVerified: blocks,
                    ivfcBytesVerified: bytes,
                    files: written.sorted { $0.path < $1.path },
                    totalBytes: total,
                    steps: steps
                )
            }
        }

        throw Error.noCandidateVerified(tried: tried, sectionIndex: candidates[0].index)
    }

    /// Writes every entry, streaming, to a temporary name first.
    private static func writeFiles(
        entries: [RomFS.Entry],
        section: SectionReader,
        romfsOffset: UInt64,
        output: URL
    ) throws -> [File] {
        var written: [File] = []
        let manager = FileManager.default

        for entry in entries {
            let destination = output.appendingPathComponent(entry.path)
            let directory = destination.deletingLastPathComponent()
            do {
                try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            } catch {
                throw Error.writeFailed(entry.path, error.localizedDescription)
            }

            // The bytes are re-read through the section reader rather than hashed
            // on the way past, so what is hashed is exactly what is written.
            let temporary = directory.appendingPathComponent("." + destination.lastPathComponent + ".part")
            try? manager.removeItem(at: temporary)
            guard manager.createFile(atPath: temporary.path, contents: nil) else {
                throw Error.writeFailed(entry.path, "the temporary file could not be created")
            }
            let handle: FileHandle
            do { handle = try FileHandle(forWritingTo: temporary) }
            catch { throw Error.writeFailed(entry.path, error.localizedDescription) }

            var hasher = SHA256()
            do {
                var done: UInt64 = 0
                while done < entry.size {
                    let want = Int(min(UInt64(chunkSize), entry.size - done))
                    let bytes = try section.read(offset: romfsOffset + entry.offset + done, length: want)
                    hasher.update(data: Data(bytes))
                    try handle.write(contentsOf: Data(bytes))
                    done += UInt64(bytes.count)
                }
                try handle.close()
            } catch {
                try? handle.close()
                try? manager.removeItem(at: temporary)
                throw Error.writeFailed(entry.path, error.localizedDescription)
            }

            // Rename only now that the file is complete.
            do {
                try? manager.removeItem(at: destination)
                try manager.moveItem(at: temporary, to: destination)
            } catch {
                try? manager.removeItem(at: temporary)
                throw Error.writeFailed(entry.path, error.localizedDescription)
            }

            written.append(File(
                path: entry.path,
                bytes: Int(entry.size),
                sha256: hasher.finalize().map { String(format: "%02x", $0) }.joined()
            ))
        }
        return written
    }
}
