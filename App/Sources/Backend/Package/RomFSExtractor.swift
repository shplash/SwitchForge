import Foundation
import CryptoKit

/// Extracts a Program NCA's RomFS section: the game's data.
///
/// The order is the point, and it is the same discipline ExeFS uses:
///
///   section → IVFC master hash → every IVFC level → RomFS metadata → files → read back
///
/// Nothing is written until the IVFC chain has passed.
///
/// **Transactional output.** Files are never written straight into the published
/// folder. They go into a staging folder next to it, each one to a `.part` name
/// that is renamed only once its bytes are complete; the published folder is
/// replaced only after every file has been read back and a manifest has been
/// written and checked. A previous successful extraction is therefore still
/// intact if this run fails, and a folder without a valid manifest is never
/// mistaken for a finished one.
///
///     <parent>/RomFS.partial/     staging: files/ and checkpoint.json
///     <parent>/RomFS/             published: files/ and manifest.json
///     <parent>/RomFS.previous/    the old one, only while publishing
///
/// **Resume.** `checkpoint.json` in the staging folder records the source identity
/// and the SHA-256 of every file already written. A later run with the same
/// identity skips those files and re-reads the rest; a run with a different
/// identity (a different package, NCA, section, key derivation or tool version)
/// discards the staging folder rather than mixing two extractions together. The
/// checkpoint holds no key material: only a key *label*, which names a key
/// derivation and not a value.
///
/// **Memory.** A RomFS section is the whole game. It is never held: `SectionReader`
/// decrypts aligned chunks on demand, each file is streamed in bounded pieces,
/// and read-back hashes the file in bounded pieces too. The only thing that grows
/// with the game is the file list and the on-disk output.
enum RomFSExtractor {

    /// Bumped whenever the layout or the meaning of a manifest changes, so an old
    /// manifest is refused rather than trusted.
    static let manifestFormat = 1
    static let toolName = "SwitchForge RomFS extractor"
    /// Part of the resume identity: a different chunk size is a different
    /// extraction, even though the output would be the same bytes.
    static let chunkSize = 1 << 20
    /// How many files may be written between checkpoint writes. Writing the whole
    /// checkpoint after every file would make a 100,000-file game quadratic in I/O;
    /// never writing it would lose the whole run.
    static let checkpointInterval = 32

    static let manifestName = "manifest.json"
    static let checkpointName = "checkpoint.json"
    static let filesFolderName = "files"

    struct Step {
        var title: String
        var detail: String
    }

    struct File: Codable, Equatable {
        var path: String
        var bytes: Int
        var sha256: String
    }

    /// What a finished extraction claims, in a form that can be re-checked.
    ///
    /// `digest` covers every other field, so a manifest edited on disk is refused
    /// instead of being read as the truth about files that no longer match it.
    struct Manifest: Codable {
        var format: Int
        var tool: String
        var identity: String
        var packageName: String
        var programID: String
        var sectionIndex: Int
        var sectionOffset: UInt64
        var sectionLength: UInt64
        var keyLabel: String
        var cipher: String
        var romfsOffset: UInt64
        var imageLength: UInt64
        var chunkSize: Int
        var ivfcBlocks: Int
        var ivfcBytes: UInt64
        var files: [File]
        var totalBytes: Int
        var digest: String
    }

    /// The staging folder's record of work already done, keyed by source identity.
    struct Checkpoint: Codable {
        var format: Int
        var identity: String
        var files: [File]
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
        /// Where the published manifest is.
        var manifestPath: String
        /// Files this run wrote.
        var extractedFiles: Int
        /// Files a previous run had already written and this run only re-checked.
        var reusedFiles: Int
        /// True when a complete, matching extraction already existed and nothing
        /// was written at all.
        var alreadyComplete: Bool
        var steps: [Step]
    }

    enum Error: LocalizedError {
        case noRomFSSection(String)
        case unsupportedHashType(UInt8)
        case noCandidateVerified(tried: [String], sectionIndex: Int)
        case writeFailed(String, String)
        case readBackMismatch(path: String, expected: String, found: String)
        case readBackSize(path: String, expected: Int, found: Int)
        case noFiles
        case duplicatePath(String)
        case caseCollision(String, String)
        case cancelled(Int, Int)
        case manifestInvalid(String)
        case publishFailed(String)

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
            case .readBackMismatch(let path, let expected, let found):
                return "\(path) was written but reading it back gave SHA-256 \(found.prefix(16))… instead of "
                    + "\(expected.prefix(16))…, so the file on disk is not the file that was checked. "
                    + "Nothing was published."
            case .readBackSize(let path, let expected, let found):
                return "\(path) should be \(expected) bytes but reading it back gave \(found), so the file on "
                    + "disk is not the file that was written. Nothing was published."
            case .noFiles:
                return "The RomFS lists no files, so there is nothing to extract."
            case .duplicatePath(let path):
                return "The RomFS lists \(path) more than once, so the image's metadata is damaged and one of "
                    + "the two would silently replace the other. Nothing was published."
            case .caseCollision(let first, let second):
                return "The RomFS lists both \(first) and \(second). iOS keeps this folder on a case-insensitive "
                    + "volume, where those are one file, so one would overwrite the other. Nothing was published."
            case .cancelled(let done, let total):
                if total == 0 {
                    return "Extraction was stopped before any file was written, so nothing was published."
                }
                return "Extraction was stopped after \(done) of \(total) file(s). What was written is kept so "
                    + "the next run can resume; nothing was published."
            case .manifestInvalid(let why):
                return "The extraction manifest does not describe this extraction: \(why)"
            case .publishFailed(let why):
                return "The verified extraction could not be moved into place: \(why)"
            }
        }
    }

    // MARK: - Paths

    /// The staging folder a run writes into, next to the published one.
    static func stagingFolder(for output: URL) -> URL {
        output.deletingLastPathComponent()
            .appendingPathComponent(output.lastPathComponent + ".partial", isDirectory: true)
    }

    static func previousFolder(for output: URL) -> URL {
        output.deletingLastPathComponent()
            .appendingPathComponent(output.lastPathComponent + ".previous", isDirectory: true)
    }

    static func manifestURL(for output: URL) -> URL {
        output.appendingPathComponent(manifestName)
    }

    // MARK: - Extracting

    /// Extracts `header`'s RomFS section and publishes it at `output`.
    ///
    /// `isCancelled` is asked between files. It exists because iOS may background
    /// the app at any moment and because a user must be able to stop a build that
    /// will take an hour; a cancelled run keeps its staging folder and publishes
    /// nothing.
    static func extract(
        package: URL,
        scan: PackageScan,
        member: PackageScan.Member,
        header: NCAHeader,
        keys: KeySet,
        output: URL,
        isCancelled: () -> Bool = { false }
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
        // Named so the failure reports the section that was actually tried last, not
        // whichever one happened to be first in the list.
        var lastSectionIndex = candidates[0].index
        /// A section this reader cannot open at all, whatever the key.
        ///
        /// Kept so the refusal names the real problem. A patch (BKTR) section declares
        /// encryption type 4 and was never decryptable here; reporting that as "no key
        /// reproduced the master hash" sent the search after keys that could not help.
        var unsupported: SectionReader.Error?
        for section in candidates {
            lastSectionIndex = section.index
            let fsHeader = NCADecryptor.sectionHeader(decryptedHeader: header.raw, index: section.index)
            let ivfc: IVFC
            do {
                ivfc = try IVFC.parse(
                    fsHeader: Array(header.raw[(0x400 + section.index * 0x200)..<(0x600 + section.index * 0x200)])
                )
            } catch { throw Error.noRomFSSection(error.localizedDescription) }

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
                let sectionReader: SectionReader
                do {
                    sectionReader = try SectionReader(
                        reader: reader,
                        sectionOffset: section.offset,
                        sectionLength: section.length,
                        key: candidate.key,
                        ctrValue: fsHeader.ctrValue,
                        encryptionType: fsHeader.encryptionType,
                        // A CTR section's counter counts from the section's place in the
                        // NCA, not from its place in the package it is stored in.
                        ncaBaseOffset: header.baseOffset
                    )
                } catch let error as SectionReader.Error {
                    // The section's declared encryption does not depend on which key is
                    // offered, so every candidate fails in exactly the same way. The
                    // reason is kept and `tried` stays empty, which is what lets the
                    // refusal say "this section cannot be read" instead of "no key was
                    // right" — the first needs a feature, the second needs a key.
                    switch error {
                    case .unsupportedEncryption, .badKeyLength, .badGeometry:
                        unsupported = error
                        continue
                    case .outOfRange, .shortRead:
                        throw error
                    }
                }
                tried.append(label)

                // The master hash alone is the cheap, decisive test: it covers the
                // section's first hash table, which only the right key reproduces.
                //
                // A stop is rethrown rather than swallowed as "this key did not work":
                // `try?` here would turn every remaining candidate into a wasted
                // attempt and end in a key-mismatch message for a build the user
                // stopped.
                do {
                    _ = try IVFC.verify(
                        section: sectionReader, header: ivfc, through: 1, isCancelled: isCancelled
                    )
                } catch IVFC.Error.cancelled {
                    throw stoppedBeforeWriting
                } catch {
                    continue
                }

                steps.append(Step(
                    title: "Section \(section.index) identified",
                    detail: "RomFS at 0x\(String(section.offset, radix: 16)), "
                        + "\(ByteText.string(Int64(clamping: section.length))), declared \(fsHeader.encryptionLabel)"
                ))
                steps.append(Step(title: "Section decrypted", detail: "with \(candidate.label)"))
                steps.append(Step(
                    title: "IVFC master hash verified",
                    detail: "the section's first hash table matches the master hash in its FS header; "
                        + "header declares \(ivfc.layerCount) layers (master hash + \(ivfc.levels.count) levels), "
                        + "RomFS data is level \(IVFC.dataLevelIndex) at 0x\(String(ivfc.romfsOffset, radix: 16))"
                ))

                // Proven. Now walk the whole chain before touching the disk.
                let reports: [IVFC.LevelReport]
                do {
                    reports = try IVFC.verify(section: sectionReader, header: ivfc, isCancelled: isCancelled)
                } catch IVFC.Error.cancelled {
                    throw stoppedBeforeWriting
                }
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
                try checkForDuplicates(entries)
                steps.append(Step(
                    title: "RomFS metadata parsed",
                    detail: "\(entries.count) file(s) at 0x\(String(romfsOffset, radix: 16)), "
                        + "\(ByteText.string(Int64(clamping: romfsLength))) of image"
                ))

                let identity = sourceIdentity(
                    package: package,
                    packageSize: reader.size,
                    member: member,
                    header: header,
                    section: section,
                    keyLabel: candidate.label,
                    romfsOffset: romfsOffset,
                    imageLength: romfsLength
                )

                // A complete extraction of exactly this source is already published:
                // re-verify it rather than writing gigabytes a second time.
                if let manifest = try? loadManifest(at: output),
                   manifest.identity == identity,
                   (try? verifyPublished(manifest: manifest, at: output)) != nil {
                    steps.append(Step(
                        title: "Already extracted",
                        detail: "the published manifest matches this source, so its \(manifest.files.count) "
                            + "file(s) were re-checked and nothing was rewritten"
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
                        files: manifest.files,
                        totalBytes: manifest.totalBytes,
                        manifestPath: manifestURL(for: output).path,
                        extractedFiles: 0,
                        reusedFiles: manifest.files.count,
                        alreadyComplete: true,
                        steps: steps
                    )
                }

                let template = Manifest(
                    format: manifestFormat,
                    tool: toolName,
                    identity: identity,
                    packageName: package.lastPathComponent,
                    programID: String(format: "%016llx", header.programId),
                    sectionIndex: section.index,
                    sectionOffset: section.offset,
                    sectionLength: section.length,
                    keyLabel: candidate.label,
                    cipher: candidate.key.count == 32 ? "AES-XTS" : "AES-CTR",
                    romfsOffset: romfsOffset,
                    imageLength: romfsLength,
                    chunkSize: chunkSize,
                    ivfcBlocks: blocks,
                    ivfcBytes: bytes,
                    files: [],
                    totalBytes: 0,
                    digest: ""
                )

                let published = try publish(
                    entries: entries,
                    section: sectionReader,
                    romfsOffset: romfsOffset,
                    output: output,
                    identity: identity,
                    manifest: template,
                    isCancelled: isCancelled,
                    steps: &steps
                )

                return Result(
                    packageName: package.lastPathComponent,
                    sectionIndex: section.index,
                    sectionBytes: section.length,
                    keyLabel: candidate.label,
                    cipher: candidate.key.count == 32 ? "AES-XTS" : "AES-CTR",
                    declaredEncryption: fsHeader.encryptionLabel,
                    ivfcBlocksVerified: blocks,
                    ivfcBytesVerified: bytes,
                    files: published.files,
                    totalBytes: published.totalBytes,
                    manifestPath: manifestURL(for: output).path,
                    extractedFiles: published.extracted,
                    reusedFiles: published.reused,
                    alreadyComplete: false,
                    steps: steps
                )
            }
        }

        // Nothing could even be attempted: name the reason rather than claiming that
        // every key was wrong. This is the branch a patch (BKTR) update lands in.
        if tried.isEmpty, let unsupported { throw unsupported }

        throw Error.noCandidateVerified(tried: tried, sectionIndex: lastSectionIndex)
    }

    /// A stop during verification, before the file list is known.
    ///
    /// `Error.cancelled` carries how many files were written because that is what the
    /// user needs to know when it happens mid-extraction; a stop during verification is
    /// before any file, and `cancelled(0, 0)` says exactly that.
    private static let stoppedBeforeWriting = Error.cancelled(0, 0)

    /// Two entries resolving to the same path would silently overwrite each other,
    /// and the manifest would then describe a file the user does not have.
    ///
    /// **Case-only collisions are refused, and that is a deliberate, conservative choice
    /// rather than a claim about iOS.** A RomFS is case-sensitive: `A.txt` and `a.txt` are
    /// two files. Whether the extraction's destination volume is case-sensitive depends on
    /// how the volume was formatted — APFS can be either — and Apple's guidance is for an
    /// app to assume case-sensitive names, not that every device is case-insensitive. So
    /// the honest position is: this cannot be decided reliably at run time from the APIs
    /// this project uses, and writing both names would silently lose one file on a
    /// case-insensitive volume and produce a read-back failure that names neither cause.
    /// Refusing says what is wrong and loses nothing.
    ///
    /// The consequence is that a game holding two files whose names differ only in case
    /// cannot be extracted here yet. That is a real limitation, recorded as one; it is not
    /// a silent overwrite.
    private static func checkForDuplicates(_ entries: [RomFS.Entry]) throws {
        var seen = Set<String>()
        var folded: [String: String] = [:]
        for entry in entries {
            guard seen.insert(entry.path).inserted else {
                throw Error.duplicatePath(entry.path)
            }
            let key = entry.path.lowercased()
            if let other = folded[key], other != entry.path {
                throw Error.caseCollision(other, entry.path)
            }
            folded[key] = entry.path
        }
    }

    /// Everything that makes one extraction different from another.
    ///
    /// It names the key derivation rather than carrying any key: `keyLabel` is a
    /// string like "key_area_key_application_0c, CTR entry 2". No key byte, no
    /// title key and no decrypted content ever reaches the checkpoint.
    static func sourceIdentity(
        package: URL,
        packageSize: UInt64,
        member: PackageScan.Member,
        header: NCAHeader,
        section: (index: Int, offset: UInt64, length: UInt64),
        keyLabel: String,
        romfsOffset: UInt64,
        imageLength: UInt64
    ) -> String {
        let description = [
            "format \(manifestFormat)",
            "tool \(toolName)",
            "chunk \(chunkSize)",
            "package \(package.lastPathComponent) \(packageSize)",
            "member \(member.name) at \(member.absoluteOffset) size \(member.size)",
            "program \(String(format: "%016llx", header.programId))",
            "section \(section.index) at \(section.offset) length \(section.length)",
            "key \(keyLabel)",
            "romfs \(romfsOffset) \(imageLength)"
        ].joined(separator: "\n")
        return SHA256.hash(data: Data(description.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Publishing

    private struct Published {
        var files: [File]
        var totalBytes: Int
        var extracted: Int
        var reused: Int
    }

    /// Writes every file into the staging folder, verifies them, and only then
    /// replaces the published folder.
    private static func publish(
        entries: [RomFS.Entry],
        section: SectionReader,
        romfsOffset: UInt64,
        output: URL,
        identity: String,
        manifest template: Manifest,
        isCancelled: () -> Bool,
        steps: inout [Step]
    ) throws -> Published {
        let manager = FileManager.default
        let staging = stagingFolder(for: output)
        let filesRoot = staging.appendingPathComponent(filesFolderName, isDirectory: true)

        let checkpoint = loadCheckpoint(at: staging, identity: identity, steps: &steps)

        do {
            try manager.createDirectory(at: filesRoot, withIntermediateDirectories: true)
        } catch {
            throw Error.writeFailed(filesFolderName, error.localizedDescription)
        }

        // Known hashes from an earlier run, so a file that is already there and
        // already right does not cost a re-read of the game.
        var known: [String: File] = [:]
        for file in checkpoint.files { known[file.path] = file }

        var written: [File] = []
        written.reserveCapacity(entries.count)
        var extracted = 0
        var reused = 0

        for (position, entry) in entries.enumerated() {
            if isCancelled() {
                saveCheckpoint(Checkpoint(format: manifestFormat, identity: identity, files: written), at: staging)
                throw Error.cancelled(position, entries.count)
            }

            let destination = filesRoot.appendingPathComponent(entry.path)
            do {
                try manager.createDirectory(
                    at: destination.deletingLastPathComponent(), withIntermediateDirectories: true
                )
            } catch {
                throw Error.writeFailed(entry.path, error.localizedDescription)
            }

            // A file the checkpoint already describes, whose bytes on disk still
            // match, is not rewritten. The read-back below proves it again anyway,
            // so this can only save time, never correctness.
            if let record = known[entry.path],
               record.bytes == Int(entry.size),
               let onDisk = try? hashFile(at: destination),
               onDisk.bytes == record.bytes,
               onDisk.sha256 == record.sha256 {
                written.append(record)
                reused += 1
                continue
            }

            let record = try write(entry: entry, section: section, romfsOffset: romfsOffset, to: destination)
            written.append(record)
            extracted += 1

            if extracted % checkpointInterval == 0 {
                saveCheckpoint(Checkpoint(format: manifestFormat, identity: identity, files: written), at: staging)
            }
        }

        saveCheckpoint(Checkpoint(format: manifestFormat, identity: identity, files: written), at: staging)

        steps.append(Step(
            title: "Files written",
            detail: "\(extracted) written"
                + (reused > 0 ? ", \(reused) reused from an earlier run that stopped part-way" : "")
        ))

        // Read every file back, in bounded pieces. A write that silently truncated
        // is not an extraction, and a whole file is never loaded to find out.
        for record in written {
            let url = filesRoot.appendingPathComponent(record.path)
            let onDisk: (bytes: Int, sha256: String)
            do { onDisk = try hashFile(at: url) }
            catch { throw Error.writeFailed(record.path, error.localizedDescription) }
            guard onDisk.bytes == record.bytes else {
                throw Error.readBackSize(path: record.path, expected: record.bytes, found: onDisk.bytes)
            }
            guard onDisk.sha256 == record.sha256 else {
                throw Error.readBackMismatch(path: record.path, expected: record.sha256, found: onDisk.sha256)
            }
        }
        let total = written.reduce(0) { $0 + $1.bytes }
        steps.append(Step(
            title: "Files validated",
            detail: "every written file was read back in \(ByteText.string(Int64(chunkSize))) pieces and its "
                + "SHA-256 matched the bytes read from the game"
        ))

        // The manifest, and its own digest, before anything is published.
        var manifest = template
        manifest.files = written.sorted { $0.path < $1.path }
        manifest.totalBytes = total
        manifest.digest = digest(of: manifest)
        try writeManifest(manifest, to: staging)
        do {
            _ = try loadManifest(at: staging)
        } catch {
            throw Error.manifestInvalid(error.localizedDescription)
        }
        steps.append(Step(
            title: "Manifest written",
            detail: "\(manifest.files.count) file(s), \(ByteText.string(Int64(total))), digest "
                + "\(manifest.digest.prefix(16))… checked against itself"
        ))

        // Publish. The old folder is moved aside rather than deleted, so a crash in
        // the middle of the swap still leaves one complete extraction on disk.
        let previous = previousFolder(for: output)
        do {
            try? manager.removeItem(at: previous)
            if manager.fileExists(atPath: output.path) {
                try manager.moveItem(at: output, to: previous)
            }
            try manager.moveItem(at: staging, to: output)
        } catch {
            // Put the old one back if the new one could not be moved in.
            if !manager.fileExists(atPath: output.path), manager.fileExists(atPath: previous.path) {
                try? manager.moveItem(at: previous, to: output)
            }
            throw Error.publishFailed(error.localizedDescription)
        }
        try? manager.removeItem(at: previous)
        steps.append(Step(
            title: "Published",
            detail: "\(output.lastPathComponent) now holds \(manifest.files.count) verified file(s) and its manifest"
        ))

        return Published(files: manifest.files, totalBytes: total, extracted: extracted, reused: reused)
    }

    /// Writes one file, streaming, to a `.part` name that is renamed only once the
    /// file is complete. Returns what was written and its hash.
    private static func write(
        entry: RomFS.Entry,
        section: SectionReader,
        romfsOffset: UInt64,
        to destination: URL
    ) throws -> File {
        let manager = FileManager.default
        let temporary = destination.deletingLastPathComponent()
            .appendingPathComponent("." + destination.lastPathComponent + ".part")
        try? manager.removeItem(at: temporary)
        guard manager.createFile(atPath: temporary.path, contents: nil) else {
            throw Error.writeFailed(entry.path, "the temporary file could not be created")
        }
        let handle: FileHandle
        do { handle = try FileHandle(forWritingTo: temporary) }
        catch { throw Error.writeFailed(entry.path, error.localizedDescription) }

        var hasher = SHA256()
        var total = 0
        do {
            var done: UInt64 = 0
            while done < entry.size {
                let want = Int(min(UInt64(chunkSize), entry.size - done))
                let bytes = try section.read(offset: romfsOffset + entry.offset + done, length: want)
                guard !bytes.isEmpty else {
                    throw Error.writeFailed(
                        entry.path,
                        "the section returned no bytes at 0x"
                            + String(romfsOffset + entry.offset + done, radix: 16)
                    )
                }
                hasher.update(data: Data(bytes))
                try handle.write(contentsOf: Data(bytes))
                total += bytes.count
                done += UInt64(bytes.count)
            }
            try handle.synchronize()
            try handle.close()
        } catch {
            try? handle.close()
            try? manager.removeItem(at: temporary)
            if let known = error as? RomFSExtractor.Error { throw known }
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

        return File(
            path: entry.path,
            bytes: total,
            sha256: hasher.finalize().map { String(format: "%02x", $0) }.joined()
        )
    }

    // MARK: - Hashing without loading a file

    /// The size and SHA-256 of a file, read in bounded pieces.
    ///
    /// This is the whole reason read-back is affordable: a game's RomFS holds
    /// multi-gigabyte files, and `Data(contentsOf:)` on one of those would be
    /// enough to get the app killed on a phone with 8 GB shared with everything.
    static func hashFile(at url: URL, chunk: Int = chunkSize) throws -> (bytes: Int, sha256: String) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        var total = 0
        while true {
            let piece = try handle.read(upToCount: chunk) ?? Data()
            if piece.isEmpty { break }
            hasher.update(data: piece)
            total += piece.count
        }
        return (total, hasher.finalize().map { String(format: "%02x", $0) }.joined())
    }

    // MARK: - The manifest

    /// The digest that makes a manifest self-checking.
    ///
    /// It covers every other field and every file's path, length and hash, sorted
    /// by path so two encoders cannot disagree. `digest` itself is not covered,
    /// which is what lets it be written last.
    static func digest(of manifest: Manifest) -> String {
        var text = [
            "format \(manifest.format)",
            "tool \(manifest.tool)",
            "identity \(manifest.identity)",
            "package \(manifest.packageName)",
            "program \(manifest.programID)",
            "section \(manifest.sectionIndex) \(manifest.sectionOffset) \(manifest.sectionLength)",
            "key \(manifest.keyLabel)",
            "cipher \(manifest.cipher)",
            "romfs \(manifest.romfsOffset) \(manifest.imageLength)",
            "chunk \(manifest.chunkSize)",
            "ivfc \(manifest.ivfcBlocks) \(manifest.ivfcBytes)",
            "total \(manifest.totalBytes)"
        ].joined(separator: "\n")
        for file in manifest.files.sorted(by: { $0.path < $1.path }) {
            text += "\n\(file.sha256) \(file.bytes) \(file.path)"
        }
        return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func loadManifest(at folder: URL) throws -> Manifest {
        let url = manifestURL(for: folder)
        guard let data = try? Data(contentsOf: url) else {
            throw Error.manifestInvalid("there is no \(manifestName) at \(url.path)")
        }
        let manifest: Manifest
        do { manifest = try JSONDecoder().decode(Manifest.self, from: data) }
        catch { throw Error.manifestInvalid("it is not readable: \(error.localizedDescription)") }
        guard manifest.format == manifestFormat else {
            throw Error.manifestInvalid("it is format \(manifest.format), and this build writes \(manifestFormat)")
        }
        guard manifest.digest == digest(of: manifest) else {
            throw Error.manifestInvalid("its digest does not cover its own contents, so it was edited")
        }
        return manifest
    }

    private static func writeManifest(_ manifest: Manifest, to folder: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data: Data
        do { data = try encoder.encode(manifest) }
        catch { throw Error.manifestInvalid("it could not be encoded: \(error.localizedDescription)") }

        let destination = manifestURL(for: folder)
        let temporary = destination.deletingLastPathComponent()
            .appendingPathComponent("." + manifestName + ".part")
        do {
            try data.write(to: temporary, options: .atomic)
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: temporary, to: destination)
        } catch {
            throw Error.publishFailed("the manifest could not be written: \(error.localizedDescription)")
        }
    }

    /// Re-checks a published extraction against its own manifest.
    ///
    /// Used when a run finds a manifest that already matches its source: the
    /// answer "it is already done" is only worth anything if the files it claims
    /// are still on disk with those hashes.
    static func verifyPublished(manifest: Manifest, at folder: URL) throws {
        let root = folder.appendingPathComponent(filesFolderName, isDirectory: true)
        var total = 0
        for file in manifest.files {
            let url = root.appendingPathComponent(file.path)
            let onDisk: (bytes: Int, sha256: String)
            do { onDisk = try hashFile(at: url) }
            catch { throw Error.manifestInvalid("\(file.path) is missing from the published extraction") }
            guard onDisk.bytes == file.bytes else {
                throw Error.readBackSize(path: file.path, expected: file.bytes, found: onDisk.bytes)
            }
            guard onDisk.sha256 == file.sha256 else {
                throw Error.readBackMismatch(path: file.path, expected: file.sha256, found: onDisk.sha256)
            }
            total += onDisk.bytes
        }
        guard total == manifest.totalBytes else {
            throw Error.manifestInvalid(
                "the files add up to \(total) bytes and the manifest says \(manifest.totalBytes)"
            )
        }
    }

    // MARK: - The checkpoint

    private static func checkpointURL(in staging: URL) -> URL {
        staging.appendingPathComponent(checkpointName)
    }

    /// The staging folder's checkpoint, or an empty one.
    ///
    /// A checkpoint for a different identity is discarded along with the staged
    /// files it describes: mixing two sources would produce a folder whose files
    /// come from neither one.
    private static func loadCheckpoint(
        at staging: URL,
        identity: String,
        steps: inout [Step]
    ) -> Checkpoint {
        let empty = Checkpoint(format: manifestFormat, identity: identity, files: [])
        let url = checkpointURL(in: staging)
        guard FileManager.default.fileExists(atPath: url.path) else { return empty }

        func discard(_ why: String) -> Checkpoint {
            try? FileManager.default.removeItem(
                at: staging.appendingPathComponent(filesFolderName, isDirectory: true)
            )
            steps.append(Step(title: "Staging discarded", detail: why))
            return empty
        }

        guard let data = try? Data(contentsOf: url),
              let checkpoint = try? JSONDecoder().decode(Checkpoint.self, from: data)
        else {
            return discard("its checkpoint could not be read, so it was cleared")
        }
        guard checkpoint.format == manifestFormat, checkpoint.identity == identity else {
            return discard("the staging folder held a different source or an older format, so it was cleared")
        }
        if !checkpoint.files.isEmpty {
            steps.append(Step(
                title: "Resuming",
                detail: "an earlier run of this same source left \(checkpoint.files.count) file(s) staged"
            ))
        }
        return checkpoint
    }

    private static func saveCheckpoint(_ checkpoint: Checkpoint, at staging: URL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(checkpoint) else { return }
        try? data.write(to: checkpointURL(in: staging), options: .atomic)
    }
}
