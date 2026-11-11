import Foundation

/// The conversion backend.
///
/// Every stage here either does real work and proves it, or reports exactly why
/// it cannot. There is no stage that reports success without producing its
/// output. See `docs/technical-research.md` for the evidence behind each
/// blocker, and `docs/architecture.md` for how the stages fit together.
struct BuildPipeline {

    struct Context {
        var layout: StorageLayout
        var game: GameRecord
        var keySummary: KeyFileSummary?
        var kind: PipelineKind
        /// The job being run, so a stage that writes files has one folder of its
        /// own under `Builds`.
        var jobID: UUID
    }

    enum StageOutcome {
        case done(String)
        case skipped(String)
        /// The stage cannot run yet, and this says why in the user's terms.
        case blocked(String)
        case failed(String)
    }

    typealias Reporter = (LogLine) -> Void

    static func run(stage: BuildStage, context: Context, report: Reporter) async -> StageOutcome {
        switch stage.id {
        case "import":
            return await importStage(context: context, report: report)
        case "keys":
            return keysStage(context: context)
        case "extract":
            return await extractStage(context: context, report: report)
        case "rewrite":
            return rewriteStage(context: context)
        case "split":
            return splitStage(context: context)
        case "metal":
            return await metalStage(context: context, report: report)
        case "link":
            return linkStage(context: context)
        case "package":
            return packageStage(context: context)
        case "data":
            return dataStage(context: context)
        default:
            return .failed("The stage \(stage.id) is not implemented in this build.")
        }
    }

    // MARK: - Reading the package

    /// Reads every imported file's container and NCA headers.
    ///
    /// This is deliberately more than the old "recognised" check. A header match
    /// only proves the file starts with the right four bytes; here the PFS0 entry
    /// table is parsed and each NCA header is decrypted, so the result says what
    /// the package actually contains. Without keys it still validates the
    /// container and reports that the NCA headers could not be read, rather than
    /// calling the package understood.
    private static func importStage(context: Context, report: Reporter) async -> StageOutcome {
        let folder = context.layout.folder(for: context.game)
        let files = PackageInspector.scan(folder: folder)
        guard !files.isEmpty else {
            return .failed("No files are in this game's folder. Import the game's packages again.")
        }

        let keys = loadKeys(context: context, report: report)

        var scanned = 0
        var failed = 0
        var titleIDs: [UInt64] = []
        var decryptedNCAs = 0
        var undecryptedNCAs = 0
        var totalSize: Int64 = 0

        for file in files {
            totalSize += file.size
            let url = folder.appendingPathComponent(file.relativePath)
            do {
                let scan = try await Task.detached(priority: .userInitiated) {
                    try PackageScanner.scan(url: url, keys: keys)
                }.value

                report(LogLine(level: .good, text: "\(file.relativePath): \(scan.summary)"))
                for nca in scan.ncas {
                    guard let h = nca.header else { continue }
                    report(LogLine(
                        level: .info,
                        text: "  \(nca.name): \(h.contentType.label), title \(String(format: "%016llx", h.programId)), "
                            + "master key rev \(String(format: "%02x", h.masterKeyRevision)), "
                            + "\(ByteText.string(Int64(nca.size)))"
                    ))
                }
                for nca in scan.undecryptedNCAs {
                    report(LogLine(level: .warn, text: "  \(nca.name): header not read — \(nca.headerError ?? "unknown reason")"))
                }

                scanned += 1
                decryptedNCAs += scan.ncas.count
                undecryptedNCAs += scan.undecryptedNCAs.count
                if let tid = scan.titleID { titleIDs.append(tid) }
            } catch {
                failed += 1
                report(LogLine(level: .bad, text: "\(file.relativePath): \(error.localizedDescription)"))
            }
        }

        // The available space is checked against a conservative multiple: the
        // extraction, the shader library and the packed output all coexist for a
        // while, and running out mid-build is far worse than refusing to start.
        let available = DeviceStorage.available(at: context.layout.root)
        let needed = totalSize * 2 + 10 * 1_000_000_000
        if available < needed {
            return .blocked(
                "\(scanned) package\(scanned == 1 ? "" : "s") read, \(ByteText.string(totalSize)) in total, "
                    + "but this build needs about \(ByteText.string(needed)) free and the device has "
                    + "\(ByteText.string(available)). Free space and try again."
            )
        }

        if scanned == 0 {
            return .failed("None of the \(files.count) file(s) could be read as a package.")
        }

        // A package whose NCAs were all read is a stronger result than one whose
        // headers could not be decrypted, and the note has to say which happened.
        if undecryptedNCAs > 0 && decryptedNCAs == 0 {
            return .done(
                "\(scanned) container\(scanned == 1 ? "" : "s") validated (\(ByteText.string(totalSize))), "
                    + "but no NCA header could be read, so the contents are unknown. "
                    + "Import a prod.keys that includes header_key."
            )
        }
        if failed > 0 {
            return .done(
                "\(scanned) of \(files.count) file(s) read; \(failed) could not be. "
                    + "\(decryptedNCAs) NCA header(s) decrypted."
            )
        }

        let ids = Set(titleIDs).sorted().map { String(format: "%016llx", $0) }
        return .done(
            "\(scanned) package\(scanned == 1 ? "" : "s"), \(ByteText.string(totalSize)). "
                + "\(decryptedNCAs) NCA header\(decryptedNCAs == 1 ? "" : "s") decrypted"
                + (undecryptedNCAs > 0 ? ", \(undecryptedNCAs) not" : "")
                + (ids.isEmpty ? "" : "; title \(ids.joined(separator: ", "))")
                + "."
        )
    }

    /// Checks the user's keys against the imported content, not against itself.
    ///
    /// The previous version counted key names. That proves nothing: a file can
    /// list `key_area_key_application_0c` and hold the wrong bytes for it. Here
    /// the NCA headers are decrypted with `header_key`, and the key area keys the
    /// decrypted headers ask for are checked for presence — the same test
    /// upstream's `nx_extract --keys` makes, which it describes as "the keys open
    /// all N packages".
    private static func keysStage(context: Context, report: Reporter) async -> StageOutcome {
        guard let summary = context.keySummary else {
            return .blocked("No prod.keys has been imported. Import your own key file in Settings.")
        }
        guard let keys = loadKeys(context: context, report: report) else {
            return .blocked("The key file is present but could not be read.")
        }

        let folder = context.layout.folder(for: context.game)
        let files = PackageInspector.scan(folder: folder)

        var headersRead = 0
        var headersFailed = 0
        var missing = Set<String>()
        var newestRevision = -1
        var firstHeaderError: String?

        for file in files {
            let url = folder.appendingPathComponent(file.relativePath)
            guard let scan = try? await Task.detached(priority: .userInitiated, operation: {
                try PackageScanner.scan(url: url, keys: keys)
            }).value else { continue }

            headersRead += scan.ncas.count
            headersFailed += scan.undecryptedNCAs.count
            if firstHeaderError == nil { firstHeaderError = scan.undecryptedNCAs.first?.headerError }
            missing.formUnion(scan.missingKeys(in: keys))
            if let rev = scan.newestKeyRevision { newestRevision = max(newestRevision, rev) }
        }

        let highest = summary.highestMasterKey.map { String(format: "%02x", $0) } ?? "none"
        report(LogLine(level: .info, text: "Key file lists \(summary.keyCount) names; highest master key \(highest)."))

        if headersRead == 0 {
            if let firstHeaderError {
                return .failed(
                    "No NCA header could be decrypted, so the keys could not be checked against the content. "
                        + firstHeaderError
                )
            }
            return .blocked(
                "There is no package to check the keys against. Import a game first: a key file can only "
                    + "be proven against real encrypted content."
            )
        }

        if headersFailed > 0 && headersRead == 0 {
            return .failed("The keys did not open any of the \(headersFailed) NCA header(s).")
        }

        if !missing.isEmpty {
            let list = missing.sorted().joined(separator: ", ")
            let firmware = newestRevision >= 0 ? " The newest content needs master key revision \(String(format: "%02x", newestRevision))." : ""
            return .blocked(
                "The keys opened \(headersRead) NCA header\(headersRead == 1 ? "" : "s") but lack \(list)."
                    + firmware
                    + " Dump prod.keys again from a console on that firmware or later."
            )
        }

        return .done(
            "\(headersRead) NCA header\(headersRead == 1 ? "" : "s") decrypted with header_key, and every key area "
                + "key they name is present"
                + (headersFailed > 0 ? " (\(headersFailed) header(s) still unreadable)" : "")
                + ". Values were not stored or logged."
        )
    }

    /// Reads the key file into memory for one stage. Never logged, never stored.
    private static func loadKeys(context: Context, report: Reporter) -> KeySet? {
        let url = context.layout.keys.appendingPathComponent("prod.keys")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do { return try KeySet.load(url: url) }
        catch {
            report(LogLine(level: .warn, text: "The key file could not be loaded: \(error.localizedDescription)"))
            return nil
        }
    }

    /// Real work: compiles Metal source on this device and reports what happened.
    /// The source is a self-test until the shader translation stage can produce
    /// MSL, which it cannot yet, so the note says so rather than implying a
    /// game's shaders were compiled.
    private static func metalStage(context: Context, report: Reporter) async -> StageOutcome {
        let settings = MetalCompileSettings()
        do {
            let result = try await Task.detached(priority: .userInitiated) {
                try MetalCompiler.compile(source: MetalCompiler.selfTestSource, settings: settings)
            }.value

            report(LogLine(level: .good, text: "Metal device: \(result.deviceName), MSL \(result.languageVersion)."))
            report(LogLine(level: .info,
                           text: "Compiled \(result.sourceBytes) bytes in \(String(format: "%.1f", result.durationMilliseconds)) ms; "
                               + "functions: \(result.functionNames.joined(separator: ", "))."))
            report(LogLine(level: result.computePipelineBuilt ? .good : .warn, text: result.pipelineNote))

            return .done("Runtime Metal compilation works on this device: "
                + "\(result.functionNames.count) function\(result.functionNames.count == 1 ? "" : "s") in "
                + "\(String(format: "%.1f", result.durationMilliseconds)) ms. "
                + "This was the built-in self-test program, not a game's shader.")
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    // MARK: - Extraction

    /// What the extract stage produced, so its note can name it precisely.
    private struct ExtractionResult {
        var packageName: String
        var moduleName: String
        var keyLabel: String
        var cipher: String
        var declaredEncryption: String
        var sectionBytes: Int
        var files: [String]
        var totalBytes: Int
    }

    /// Real work: decrypt the Program NCA's ExeFS and write its modules out.
    ///
    /// Nothing here reports a file as extracted on a guess. The section is accepted
    /// only once its own SHA-256 master hash matches, which no wrong key, cipher,
    /// counter or tweak order can do, and the note names the derivation that
    /// worked. RomFS is deliberately not attempted: it is a different filesystem
    /// with its own header, and for an update it is layered through a BKTR patch
    /// table. Claiming it before it works is the one thing this stage must not do.
    private static func extractStage(context: Context, report: Reporter) async -> StageOutcome {
        guard let keys = loadKeys(context: context, report: report) else {
            return .blocked(
                "No usable prod.keys is stored, so no NCA can be decrypted. Import your own key file in Settings."
            )
        }

        let folder = context.layout.folder(for: context.game)
        let files = PackageInspector.scan(folder: folder)
        guard !files.isEmpty else {
            return .failed("No files are in this game's folder. Import the game's packages again.")
        }

        // The base game's package is the one holding a Program NCA. An update or a
        // DLC container is not a failure by itself: the base may be next to it.
        var found: (url: URL, scan: PackageScan, member: PackageScan.Member)?
        for file in files {
            let url = folder.appendingPathComponent(file.relativePath)
            guard let scan = try? await Task.detached(priority: .userInitiated, operation: {
                try PackageScanner.scan(url: url, keys: keys)
            }).value else { continue }
            if let member = scan.programNCA { found = (url, scan, member); break }
        }

        guard let found else {
            return .blocked(
                "No package in this game's folder holds a Program NCA, so there is no game code to extract. "
                    + "Import the base game's package: an update or a DLC on its own has no Program NCA."
            )
        }
        guard let header = found.member.header else {
            return .failed("The Program NCA's header could not be read, so its sections cannot be located.")
        }

        let output = context.layout.builds
            .appendingPathComponent(context.jobID.uuidString, isDirectory: true)
            .appendingPathComponent("extract", isDirectory: true)
            .appendingPathComponent("ExeFS", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        } catch {
            return .failed("The extraction folder could not be created: \(error.localizedDescription)")
        }

        do {
            let result = try await Task.detached(priority: .userInitiated) {
                try extractExeFS(
                    package: found.url,
                    scan: found.scan,
                    member: found.member,
                    header: header,
                    keys: keys,
                    output: output
                )
            }.value

            report(LogLine(
                level: .good,
                text: "Section 0 of \(result.moduleName) (\(ByteText.string(Int64(result.sectionBytes)))) "
                    + "decrypted with \(result.keyLabel) using \(result.cipher); the header declared "
                    + "\(result.declaredEncryption), and the section's master hash matched."
            ))
            report(LogLine(
                level: .info,
                text: "Wrote \(result.files.count) ExeFS file(s), \(ByteText.string(Int64(result.totalBytes))), "
                    + "to Builds/\(context.jobID.uuidString)/extract/ExeFS."
            ))
            for name in result.files {
                report(LogLine(level: .info, text: "  ExeFS/\(name)"))
            }

            return .done(
                "ExeFS extracted from \(result.packageName): \(result.files.count) file(s), "
                    + "\(ByteText.string(Int64(result.totalBytes))), decrypted with \(result.keyLabel) using "
                    + "\(result.cipher) and proven by the section's own SHA-256 master hash. "
                    + "RomFS is not extracted yet, so the game's data is not here."
            )
        } catch let error as NCADecryptor.Error {
            switch error {
            case .missingKeys:
                return .blocked(error.localizedDescription)
            default:
                return .failed(error.localizedDescription)
            }
        } catch {
            return .failed("Extraction failed: \(error.localizedDescription)")
        }
    }

    /// The extraction itself, off the main actor. No key value leaves this call:
    /// only names, labels and byte counts come back.
    private static func extractExeFS(
        package: URL,
        scan: PackageScan,
        member: PackageScan.Member,
        header: NCAHeader,
        keys: KeySet,
        output: URL
    ) throws -> ExtractionResult {
        let reader = try FileRangeReader(url: package)
        defer { reader.close() }

        // A rights-ID NCA's section key comes from a ticket in the same container.
        var ticket: NCADecryptor.Ticket?
        if header.hasRightsId {
            var problem = "this NCA has a rights ID but the package holds no ticket to match it"
            for entry in scan.ticketFiles {
                let size = Int(min(entry.size, 0x1000))
                guard size > 0, let bytes = try? reader.read(entry.absoluteOffset, size), bytes.count == size else { continue }
                do {
                    ticket = try NCADecryptor.ticket(from: bytes, expectedRightsID: header.rightsId)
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
            throw NCADecryptor.Error.unsupported(
                "Section 0 of this Program NCA is \(fsHeader.fsTypeLabel), not the PartitionFS that holds "
                    + "ExeFS, so this reader cannot open it. Nothing was written."
            )
        }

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
            limit: 256 * 1024 * 1024
        )

        let (container, pfs0Offset) = try NCADecryptor.pfs0(in: sectionData)

        var names: [String] = []
        var total = 0
        for entry in container.entries {
            // The name comes out of the container and is used as a file name, so it
            // is reduced to its last path component and never joined blindly.
            let name = (entry.name as NSString).lastPathComponent
            guard !name.isEmpty, !name.hasPrefix(".") else { continue }
            let bytes = try NCADecryptor.bytes(of: entry, in: sectionData, pfs0Offset: pfs0Offset)
            try Data(bytes).write(to: output.appendingPathComponent(name), options: .atomic)
            names.append(name)
            total += bytes.count
        }
        guard !names.isEmpty else {
            throw NCADecryptor.Error.notAPFS0("its PFS0 lists no files")
        }

        return ExtractionResult(
            packageName: package.lastPathComponent,
            moduleName: member.name,
            keyLabel: sectionData.keyLabel,
            cipher: sectionData.cipher,
            declaredEncryption: sectionData.declaredEncryption,
            sectionBytes: sectionData.bytes.count,
            files: names.sorted(),
            totalBytes: total
        )
    }

    // MARK: - Stages that are not built yet
    //
    // Each of these names the specific missing component and the evidence for
    // it. They are deliberately not stubs that pretend to run: a stage that
    // cannot produce its output must not report that it did.

    private static func rewriteStage(context: Context) -> StageOutcome {
        .blocked(
            "Not built yet. The module rewriter is upstream nxnative's `patch_nso.py`, which is not "
                + "vendored here. It also depends on a game profile (a table of build IDs, cuts and "
                + "hooks) that has to exist before a build can start."
        )
    }

    private static func splitStage(context: Context) -> StageOutcome {
        .blocked(
            "Not built yet. The shader split and the SPIR-V translation are upstream's `shader_split.py`, "
                + "`dmsh_xlate` (a .NET NativeAOT build of Ryujinx's translator) and SPIRV-Cross. None of "
                + "them is vendored here, and the translator is a per-architecture native binary."
        )
    }

    private static func linkStage(context: Context) -> StageOutcome {
        .blocked(
            "Not built yet, and this is the hardest stage. Upstream links the game's rewritten modules "
                + "into the app executable as Mach-O sections with `clang` and `ld64.lld` from LLVM. "
                + "Doing that on the device needs a linker that runs here, plus a prebuilt host object "
                + "library to link against. Neither exists in this project yet."
        )
    }

    private static func packageStage(context: Context) -> StageOutcome {
        .blocked(
            "Not built yet. An IPA is only worth writing once there is an app bundle to put in it. "
                + "Packaging an empty Payload would produce a file that looks like an IPA and cannot install."
        )
    }

    private static func dataStage(context: Context) -> StageOutcome {
        .blocked(
            "Not built yet. The split data archive is written from the extracted game files, so it "
                + "depends on the extraction stage."
        )
    }
}
