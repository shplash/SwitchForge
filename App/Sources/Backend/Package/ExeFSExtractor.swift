import Foundation
import CryptoKit

/// Turns a Program NCA's section 0 into the files it holds, and proves each step.
///
/// The order is the point. Decrypting is not extracting, and a matching master
/// hash is not a matching file: the master hash covers the section's hash table,
/// and the hash table is what covers the data. So this runs
///
///   header → section → master hash → PFS0 metadata → every data block → write → read back
///
/// and writes nothing until every block has been proven. It is separate from
/// `BuildPipeline` so the same code the app runs is the code the tests drive.
enum ExeFSExtractor {

    /// One step, recorded only once it has actually succeeded.
    struct Step {
        var title: String
        var detail: String
    }

    struct File {
        var name: String
        var bytes: Int
        var sha256: String
    }

    struct Result {
        var packageName: String
        var moduleName: String
        var keyLabel: String
        var cipher: String
        var declaredEncryption: String
        var sectionBytes: Int
        var hashTableBytes: Int
        var blockSize: Int
        var dataBlocks: Int
        var verifiedBytes: Int
        var files: [File]
        var totalBytes: Int
        var steps: [Step]
        /// The build ID of the `main` module, read out of its NSO header after it was
        /// written. This is the key every per-game patch upstream keeps is indexed by.
        ///
        /// Nil means either that the ExeFS had no `main` or that its header did not
        /// parse; `moduleProblem` says which, so a build never reads as "no profile
        /// needed" when the truth is "the module could not be read".
        var moduleBuildID: String?
        var moduleProblem: String?
    }

    enum Error: LocalizedError {
        case unsupportedFormat(String)
        case writeFailed(String, String)
        case readBackMismatch(String)
        /// The build was stopped. Nothing is published, and the staging folder is
        /// removed rather than left behind as a folder that looks half-extracted.
        case cancelled(Int, Int)

        var errorDescription: String? {
            switch self {
            case .unsupportedFormat(let why):
                return why
            case .writeFailed(let name, let why):
                return "Writing \(name) failed: \(why)"
            case .readBackMismatch(let name):
                return "\(name) was written but reading it back did not reproduce the verified bytes, so the "
                    + "file on disk is not the file that was checked. Nothing is reported as extracted."
            case .cancelled(let done, let total):
                return "Extraction was stopped after \(done) of \(total) file(s). Nothing was published."
            }
        }
    }

    /// Section 0 of a Program NCA holds ExeFS. Anything else is refused by name
    /// rather than read under a wrong assumption.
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

        // Asked before the first read: a build stopped while this stage was queued must
        // not spend minutes decrypting a section nobody is waiting for.
        if isCancelled() { throw Error.cancelled(0, 0) }

        let reader = try FileRangeReader(url: package)
        defer { reader.close() }

        // The header parsed, which is already proof the header key is real, but
        // only NCA3 lays out its section headers the way this reader expects.
        guard header.magic == "NCA3" else {
            throw Error.unsupportedFormat(
                "This NCA has a \(header.magic) header. Only NCA3 encrypts its section headers the way this "
                    + "reader expects; older formats encrypt each one separately. Nothing was written."
            )
        }

        // A rights-ID NCA's section key comes from a ticket in the same container.
        var ticket: NCADecryptor.Ticket?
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

        guard let section = header.enabledSections.first(where: { $0.index == 0 }) else {
            throw NCADecryptor.Error.sectionMissing(0)
        }
        let fsHeader = NCADecryptor.sectionHeader(decryptedHeader: header.raw, index: 0)
        guard fsHeader.fsType == 1 else {
            throw Error.unsupportedFormat(
                "Section 0 of this Program NCA is \(fsHeader.fsTypeLabel), not the PartitionFS that holds ExeFS, "
                    + "so this reader cannot open it. Nothing was written."
            )
        }
        guard fsHeader.hashType == 2 else {
            throw Error.unsupportedFormat(
                "Section 0 uses hash type \(fsHeader.hashType); only HierarchicalSha256 (2) can be verified here, "
                    + "and content that cannot be verified is not extracted. Nothing was written."
            )
        }
        steps.append(Step(
            title: "Section 0 identified",
            detail: "\(fsHeader.fsTypeLabel) at 0x\(String(section.offset, radix: 16)), "
                + "\(ByteText.string(Int64(clamping: section.length))), declared \(fsHeader.encryptionLabel)"
        ))

        let candidates = NCADecryptor.sectionKeyCandidates(
            header: header, section: fsHeader, ticket: ticket, keys: keys
        )
        if candidates.isEmpty {
            let area = ["application", "ocean", "system"][min(Int(header.keyAreaEncryptionKeyIndex), 2)]
            var missing = [String(format: "key_area_key_%@_%02x", area, header.masterKeyRevision)]
            if header.hasRightsId { missing.append("a ticket carrying this title's key") }
            throw NCADecryptor.Error.missingKeys(missing)
        }

        let sectionData = try NCADecryptor.decryptSection(
            reader: reader,
            section: section,
            sectionHeader: fsHeader,
            candidates: candidates,
            limit: 256 * 1024 * 1024,
            // A CTR section's counter counts from the section's place in the NCA, so
            // the reader has to know where the NCA starts in the package.
            ncaBaseOffset: header.baseOffset
        )
        steps.append(Step(title: "Section decrypted", detail: "with \(sectionData.keyLabel) using \(sectionData.cipher)"))
        steps.append(Step(
            title: "Master hash verified",
            detail: "the SHA-256 of the section's hash table matches the one in its FS header"
        ))

        let verified = try NCADecryptor.verifyPFS0(in: sectionData)
        let count = verified.container.entries.count
        steps.append(Step(
            title: "PFS0 metadata validated",
            detail: "\(count) entr\(count == 1 ? "y" : "ies"), data at 0x\(String(verified.dataOffset, radix: 16)), "
                + "block size 0x\(String(verified.blockSize, radix: 16))"
        ))
        steps.append(Step(
            title: "Data blocks verified",
            detail: "\(verified.blocksVerified) block(s), \(ByteText.string(Int64(verified.bytesVerified))), "
                + "each SHA-256 matching its entry in the hash table"
        ))

        // Only now, with every block proven, is anything written — and then into a
        // staging folder beside the published one, so a run that stops part-way
        // cannot leave a folder that looks like a finished extraction.
        let staging = output.deletingLastPathComponent()
            .appendingPathComponent(output.lastPathComponent + ".partial", isDirectory: true)
        let manager = FileManager.default
        do {
            try? manager.removeItem(at: staging)
            try manager.createDirectory(at: staging, withIntermediateDirectories: true)
        } catch {
            throw Error.writeFailed(staging.lastPathComponent, error.localizedDescription)
        }

        var written: [File] = []
        var total = 0
        for entry in verified.container.entries {
            // Between files, which is where a stop is cheap: nothing has been published,
            // and the staging folder is removed rather than left as a half extraction.
            if isCancelled() {
                try? manager.removeItem(at: staging)
                throw Error.cancelled(written.count, verified.container.entries.count)
            }
            // The name comes out of the container and becomes a file name, so it is
            // reduced to its last path component and never joined blindly.
            let name = (entry.name as NSString).lastPathComponent
            guard !name.isEmpty, !name.hasPrefix(".") else { continue }
            let bytes = try NCADecryptor.bytes(of: entry, in: sectionData, pfs0Offset: verified.dataOffset)
            let digest = sha256(bytes)
            do {
                try Data(bytes).write(to: staging.appendingPathComponent(name), options: .atomic)
            } catch {
                try? manager.removeItem(at: staging)
                throw Error.writeFailed(name, error.localizedDescription)
            }
            written.append(File(name: name, bytes: bytes.count, sha256: digest))
            total += bytes.count
        }
        guard !written.isEmpty else {
            try? manager.removeItem(at: staging)
            throw NCADecryptor.Error.notAPFS0("its PFS0 lists no files to write")
        }
        steps.append(Step(
            title: "Files written",
            detail: "\(written.count) file(s), \(ByteText.string(Int64(total)))"
        ))

        // Read each one back, in bounded pieces. A write that silently truncated or
        // failed is not an extraction, and this is the only way to know from inside
        // the app.
        for file in written {
            let onDisk: (bytes: Int, sha256: String)
            do { onDisk = try RomFSExtractor.hashFile(at: staging.appendingPathComponent(file.name)) }
            catch {
                try? manager.removeItem(at: staging)
                throw Error.writeFailed(file.name, error.localizedDescription)
            }
            guard onDisk.bytes == file.bytes, onDisk.sha256 == file.sha256 else {
                try? manager.removeItem(at: staging)
                throw Error.readBackMismatch(file.name)
            }
        }
        steps.append(Step(
            title: "Files validated",
            detail: "every written file was read back in bounded pieces and its SHA-256 matched the verified "
                + "bytes"
        ))

        // Publish by rename, keeping any previous extraction until the new one is in
        // place.
        let previous = output.deletingLastPathComponent()
            .appendingPathComponent(output.lastPathComponent + ".previous", isDirectory: true)
        do {
            try? manager.removeItem(at: previous)
            if manager.fileExists(atPath: output.path) {
                try manager.moveItem(at: output, to: previous)
            }
            try manager.moveItem(at: staging, to: output)
        } catch {
            if !manager.fileExists(atPath: output.path), manager.fileExists(atPath: previous.path) {
                try? manager.moveItem(at: previous, to: output)
            }
            try? manager.removeItem(at: staging)
            throw Error.writeFailed(output.lastPathComponent, error.localizedDescription)
        }
        try? manager.removeItem(at: previous)
        steps.append(Step(
            title: "Published",
            detail: "\(output.lastPathComponent) now holds \(written.count) verified file(s)"
        ))

        // The module the game starts in, read from the file that was just published.
        //
        // Only the 0x100-byte header is read: enough to say what build this dump is,
        // which is the fact upstream's per-game tables are indexed by, without holding a
        // module of tens of megabytes in memory to answer a question about 32 bytes.
        // A refusal here is recorded rather than thrown — the extraction itself
        // succeeded, and a build must not be told the dump is bad because one header
        // could not be read.
        var buildID: String?
        var moduleProblem: String?
        if let main = written.first(where: { $0.name == "main" }) {
            let url = output.appendingPathComponent(main.name)
            do {
                let header = try NSO.readHeader(url: url)
                buildID = header.buildID
                // The segments are decoded too when the module is small enough to hold:
                // that is what proves the bytes are what the header claims, and it is
                // the first thing any rewriter has to be able to do. A large module is
                // read by its header alone and the step says which happened, rather
                // than quietly reporting less than it did.
                var detail = "main is an NSO, build ID \(header.buildID), \(header.segmentSummary)"
                if header.imageBytes <= NSO.decodeCheckBytes {
                    do {
                        let module = try NSO.load(url: url)
                        detail += "; \(module.hashesVerified.count) segment hash(es) matched"
                            + (module.decompressed.isEmpty
                                ? ""
                                : ", \(module.decompressed.count) decompressed")
                    } catch {
                        detail += "; its segments did not decode: \(error.localizedDescription)"
                    }
                } else {
                    detail += "; \(ByteText.string(Int64(clamping: header.imageBytes))) is too large to "
                        + "decode here, so its segments were not checked"
                }
                steps.append(Step(title: "Module identified", detail: detail))
            } catch {
                moduleProblem = error.localizedDescription
                steps.append(Step(
                    title: "Module header not read",
                    detail: "main is \(ByteText.string(Int64(main.bytes))), and its NSO header did not parse: "
                        + error.localizedDescription
                ))
            }
        } else {
            moduleProblem = "The ExeFS has no file named main, so there is no module build ID to record."
        }

        return Result(
            packageName: package.lastPathComponent,
            moduleName: member.name,
            keyLabel: sectionData.keyLabel,
            cipher: sectionData.cipher,
            declaredEncryption: sectionData.declaredEncryption,
            sectionBytes: sectionData.bytes.count,
            hashTableBytes: verified.hashTableBytes,
            blockSize: verified.blockSize,
            dataBlocks: verified.blocksVerified,
            verifiedBytes: verified.bytesVerified,
            files: written.sorted { $0.name < $1.name },
            totalBytes: total,
            steps: steps,
            moduleBuildID: buildID,
            moduleProblem: moduleProblem
        )
    }

    private static func sha256(_ bytes: [UInt8]) -> String {
        SHA256.hash(data: Data(bytes)).map { String(format: "%02x", $0) }.joined()
    }
}
