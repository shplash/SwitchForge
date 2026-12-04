import Foundation
import CryptoKit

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
        /// The build's cancellation signal.
        ///
        /// A stage dispatches its real work to `Task.detached`, which does **not**
        /// inherit the parent's cancellation, so `Task.isCancelled` inside a detached
        /// extraction is always false and cancelling the parent stops nothing. The
        /// signal is therefore an object passed down to the work rather than task
        /// context, and every stage asks it before it starts and at each checkpoint.
        var cancellation: CancellationToken = CancellationToken()
        /// Told what the headers and the modules said about the game, once they have said it.
        ///
        /// **Why a callback and not a field on the record.** The title ID is only
        /// knowable by decrypting an NCA header, which needs keys, so it cannot be
        /// filled at import time — and reading it out of a file name would be a guess.
        /// The same is true of the module build ID: it is inside the decrypted ExeFS, so
        /// only the extract stage can read it. Those are the two stages that establish
        /// facts, and this is how the facts reach the library without the pipeline
        /// knowing about `AppModel`.
        ///
        /// Nil means "nobody is listening", which is what a test passes.
        var resolvedFacts = GameFactsState()
        var onGameFacts: ((GameFacts) -> Void)?

        var resolvedGame: GameRecord { resolvedFacts.applying(to: game) }

        func recordGameFacts(_ facts: GameFacts) {
            resolvedFacts.merge(facts)
            onGameFacts?(facts)
        }
    }

    enum StageOutcome {
        case done(String)
        case skipped(String)
        /// The stage cannot run yet, and this says why in the user's terms.
        case blocked(String)
        case failed(String)
    }

    /// The screen's log.
    ///
    /// **A line that matters must also reach `Diagnostics`.** The build screen's log is
    /// kept in memory on the job and is not what a bug report carries: the diagnostics
    /// file is. A line that goes only through this closure is invisible in the report a
    /// user attaches, which is how six extracted ExeFS files came to be named nowhere in
    /// the artifact the README tells people to send. So every line that says *what* was
    /// done also has its own `Diagnostics` call beside it.
    typealias Reporter = (LogLine) -> Void

    static func run(stage: BuildStage, context: Context, report: Reporter) async -> StageOutcome {
        // A stage that starts after the build was cancelled must not begin: the work
        // it would dispatch runs off the main actor and would outlive the run.
        if context.cancellation.isCancelled {
            return .failed("The build was stopped before this stage started.")
        }
        switch stage.id {
        case "import":
            return await importStage(context: context, report: report)
        case "keys":
            return await keysStage(context: context, report: report)
        case "extract":
            return await extractStage(context: context, report: report)
        case "romfs":
            return await romfsStage(context: context, report: report)
        case "rewrite":
            return await rewriteStage(context: context, report: report)
        case "split":
            return await splitStage(context: context, report: report)
        case "metal":
            return await metalStage(context: context, report: report)
        case "link":
            return await linkStage(context: context, report: report)
        case "package":
            return await packageStage(context: context, report: report)
        case "data":
            return await dataStage(context: context, report: report)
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
        Diagnostics.info(.package, "Scanning \(files.count) file(s) in the game folder")
        Diagnostics.debug(.io, "Game folder", [folder.path])
        guard !files.isEmpty else {
            Diagnostics.error(.package, "No files are in the game's folder")
            return .failed("No files are in this game's folder. Import the game's packages again.")
        }

        do {
            for file in files {
                try KingCompatibilityPreflight.validateContainer(url: folder.appendingPathComponent(file.relativePath))
            }
        } catch {
            Diagnostics.warn(.package, "Unsupported compressed container", [error.localizedDescription])
            report(LogLine(level: .bad, text: error.localizedDescription))
            return .blocked(error.localizedDescription)
        }

        let keys = loadKeys(context: context, report: report)
        Diagnostics.debug(.keys, keys == nil ? "No prod.keys is available" : "prod.keys loaded")

        var scanned = 0
        var failed = 0
        var titleIDs: [UInt64] = []
        var decryptedNCAs = 0
        var undecryptedNCAs = 0
        var totalSize: Int64 = 0

        for file in files {
            totalSize += file.size
            let url = folder.appendingPathComponent(file.relativePath)
            Diagnostics.info(.package, "Reading \(file.relativePath)",
                             ["\(file.size) byte(s)", "kind \(file.kind.rawValue)"])
            do {
                let scan = try await Task.detached(priority: .userInitiated) {
                    try PackageScanner.scan(url: url, keys: keys)
                }.value

                try KingCompatibilityPreflight.validateContainer(url: url, scan: scan)
                Diagnostics.info(.package, "\(file.relativePath): \(scan.summary)")
                Diagnostics.debug(.package, scan.census)
                report(LogLine(level: .good, text: "\(file.relativePath): \(scan.summary)"))
                // The totals, so "the container was read" is never confused with
                // "the headers decrypted".
                report(LogLine(level: .info, text: "  \(scan.census)"))
                for nca in scan.ncas {
                    guard let h = nca.header else { continue }
                    let line = "\(nca.name): \(h.contentType.label), "
                        + "title \(String(format: "%016llx", h.programId)), "
                        + "master key rev \(String(format: "%02x", h.masterKeyRevision)), "
                        + "\(ByteText.string(Int64(nca.size)))"
                    Diagnostics.info(.package, line, [
                        "offset \(nca.absoluteOffset) size \(nca.size)",
                        "rights id \(h.hasRightsId ? "present" : "none")",
                        "key area index \(h.keyAreaEncryptionKeyIndex)",
                        "sections \(h.enabledSections.map { "\($0.index)@0x\(String($0.offset, radix: 16))+0x\(String($0.length, radix: 16))" }.joined(separator: " "))"
                    ])
                    report(LogLine(level: .info, text: "  \(line)"))
                }
                // Every entry a header was tried on that did not produce an NCA,
                // including ones not named `.nca`: the name is never the reason a
                // candidate is accepted or rejected.
                for member in scan.failedCandidates {
                    Diagnostics.warn(.package, "\(member.name): header not read",
                                     [member.headerError ?? "unknown reason"])
                    report(LogLine(
                        level: .warn,
                        text: "  \(member.name): header not read — \(member.headerError ?? "unknown reason")"
                    ))
                }
                // Entries that claim bytes the container does not have. These were
                // never read at all, and saying so is different from a failed
                // decryption.
                for member in scan.invalidBounds {
                    Diagnostics.warn(.package, "\(member.name): skipped, its range is outside the container",
                                     [member.boundsProblem ?? "unknown"])
                    report(LogLine(
                        level: .warn,
                        text: "  \(member.name): skipped — \(member.boundsProblem ?? "its range is outside the container")"
                    ))
                }
                // Entries too short to hold an NCA header. Without keys every entry
                // lands here for the same reason, so that case is left to the
                // summary rather than repeated once per member.
                if keys != nil {
                    for member in scan.skipped {
                        Diagnostics.debug(.package, "\(member.name): not an NCA candidate",
                                          [member.headerError ?? "too short"])
                        report(LogLine(
                            level: .info,
                            text: "  \(member.name): not an NCA candidate — \(member.headerError ?? "too short")"
                        ))
                    }
                }

                scanned += 1
                decryptedNCAs += scan.ncas.count
                undecryptedNCAs += scan.undecryptedNCAs.count
                if let tid = scan.titleID { titleIDs.append(tid) }
            } catch let error as KingCompatibilityPreflight.Refusal {
                Diagnostics.warn(.package, "Unsupported compressed container", [error.localizedDescription])
                report(LogLine(level: .bad, text: error.localizedDescription))
                return .blocked(error.localizedDescription)
            } catch {
                failed += 1
                Diagnostics.error(.package, "\(file.relativePath) could not be read", error)
                report(LogLine(level: .bad, text: "\(file.relativePath): \(error.localizedDescription)"))
            }
        }

        // The available space is checked against a conservative multiple: the
        // extraction, the shader library and the packed output all coexist for a
        // while, and running out mid-build is far worse than refusing to start.
        let available = DeviceStorage.available(at: context.layout.root)
        let needed = totalSize * 2 + 10 * 1_000_000_000
        Diagnostics.info(.io, "Space: \(available) available, \(needed) wanted", [
            "packages \(totalSize) byte(s)",
            "rule: twice the packages plus 10 GB"
        ])
        if available < needed {
            Diagnostics.error(.io, "Not enough free space to start")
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
        /// How many of the headers read carry a rights ID, which is what decides *which*
        /// key each one needs. Counted here rather than guessed at in the sentence that
        /// reports the check, so the two cannot disagree.
        var rightsIDHeaders = 0
        var missing = Set<String>()
        var newestRevision = -1
        var firstHeaderError: String?
        // What the headers say about the titles in this folder, which is the only
        // moment the app knows a title ID as a fact rather than as text in a file name.
        var baseIDs = Set<UInt64>()
        var updateIDs = Set<UInt64>()
        var addOnIDs = Set<UInt64>()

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
            for nca in scan.ncas {
                guard let header = nca.header else { continue }
                if header.hasRightsId { rightsIDHeaders += 1 }
                guard header.contentType == .program else { continue }
                switch ProgramTitle.kind(of: header.programId) {
                case .base: baseIDs.insert(header.programId)
                case .update: updateIDs.insert(header.programId)
                case .addOnContent: addOnIDs.insert(header.programId)
                case .unknown: break
                }
            }
        }

        // The base game's ID is the one the library shows. With more than one base in
        // the folder there is no single answer, so nothing is recorded rather than
        // picking one; the RomFS stage refuses that folder for the same reason.
        if baseIDs.count == 1, let base = baseIDs.first {
            let titleID = ProgramTitle.text(base)
            context.recordGameFacts(GameFacts(titleID: titleID))
            Diagnostics.info(.package, "Titles in this folder", [
                "base \(titleID)",
                "updates \(updateIDs.count), add-on content \(addOnIDs.count)"
            ])
            report(LogLine(
                level: .info,
                text: "Titles read from the headers: \(baseIDs.count) base game, "
                    + "\(updateIDs.count) update(s), \(addOnIDs.count) add-on content. "
                    + "The base game is \(titleID)."
            ))
        } else if baseIDs.isEmpty {
            Diagnostics.warn(.package, "No base-game Program NCA in this folder, so no title ID was recorded")
            report(LogLine(
                level: .warn,
                text: "No base-game Program NCA is in this folder, so there is no title ID to record."
            ))
        } else {
            let names = baseIDs.sorted().map(ProgramTitle.text)
            Diagnostics.warn(.package, "Several base games in this folder, so no title ID was recorded", names)
            report(LogLine(
                level: .warn,
                text: "\(baseIDs.count) different base games are in this folder, so no single title ID was "
                    + "recorded: \(names.joined(separator: ", "))."
            ))
        }

        let highest = summary.highestMasterKey.map { String(format: "%02x", $0) } ?? "none"
        Diagnostics.info(.keys, "Key file summary", [
            "\(summary.keyCount) name(s)",
            "highest master key \(highest)",
            "malformed \(keys.malformedNames.count), duplicate \(keys.duplicateNames.count)"
        ])
        report(LogLine(level: .info, text: "Key file lists \(summary.keyCount) names; highest master key \(highest)."))

        // Names only. A line whose value was not hex is reported by name so the
        // import can be diagnosed without ever reading a key.
        if !keys.malformedNames.isEmpty {
            Diagnostics.warn(.keys, "Key lines whose value is not hex were skipped",
                             keys.malformedNames.sorted())
            report(LogLine(
                level: .warn,
                text: "Skipped \(keys.malformedNames.count) key line(s) whose value is not hex: "
                    + keys.malformedNames.sorted().joined(separator: ", ") + "."
            ))
        }
        if !keys.duplicateNames.isEmpty {
            Diagnostics.info(.keys, "Key lines that appear more than once (the last one wins)",
                             Set(keys.duplicateNames).sorted())
            report(LogLine(
                level: .info,
                text: "Key lines that appear more than once (the last one wins): "
                    + Set(keys.duplicateNames).sorted().joined(separator: ", ") + "."
            ))
        }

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

        // The sentence has to name the checks that actually ran. It used to say "every
        // key area key they name is present", which is only half true: a rights-ID NCA
        // does not read a key area for its section key at all — its key is the title key
        // from the ticket, encrypted under `titlekek`. A log that claims a check the code
        // no longer makes is the exact thing this project keeps having to fix.
        let rightsIDCount = rightsIDHeaders
        let plainCount = headersRead - rightsIDHeaders
        var checked: [String] = []
        if plainCount > 0 {
            checked.append("the \(String(format: "key_area_key_<area>_<rev>")) for the \(plainCount) without a rights ID")
        }
        if rightsIDCount > 0 {
            checked.append("titlekek_<rev> and a ticket for the \(rightsIDCount) with one")
        }
        return .done(
            "\(headersRead) NCA header\(headersRead == 1 ? "" : "s") decrypted with header_key, and every key each "
                + "one names for its section key is present"
                + (checked.isEmpty ? "" : ": " + checked.joined(separator: ", and "))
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
        Diagnostics.info(.metal, "Compiling the built-in MSL self-test")
        do {
            let result = try await Task.detached(priority: .userInitiated) {
                try MetalCompiler.compile(source: MetalCompiler.selfTestSource, settings: settings)
            }.value

            Diagnostics.info(.metal, "Metal compilation succeeded", [
                "device \(result.deviceName)",
                "MSL \(result.languageVersion)",
                "source \(result.sourceBytes) byte(s)",
                "took \(String(format: "%.1f", result.durationMilliseconds)) ms",
                "functions \(result.functionNames.joined(separator: ", "))",
                "pipeline built \(result.computePipelineBuilt)",
                result.pipelineNote
            ])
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
            Diagnostics.error(.metal, "Metal compilation failed", error)
            return .failed(error.localizedDescription)
        }
    }

    // MARK: - Extraction

    /// Real work: decrypt the Program NCA's ExeFS and write its modules out.
    ///
    /// The stage reports a step only once that step has actually succeeded, and the
    /// steps are the proof chain: header, section, decryption, master hash, PFS0
    /// metadata, every data block, the written files, then the files read back. A
    /// master hash matching is *not* reported as "the files are correct": the
    /// master hash covers the section's hash table, and the hash table covers the
    /// data, so both are checked. Nothing is written before the blocks pass.
    ///
    /// RomFS is a separate stage with its own verification rules, because it is a
    /// different filesystem: `romfsStage` below.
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

        // Which Program NCA to use is decided from the parsed headers: the Program ID
        // says base game, update or add-on content, and only a base game may be
        // extracted on its own. File-name order decides nothing — an update's package
        // sorts beside the base game's and holds a Program NCA of its own, so taking the
        // first one found could select the update.
        let gathered = await programCandidates(folder: folder, files: files, keys: keys)
        let decision = ProgramSelector.decide(gathered.candidates)
        guard case .base(let chosen) = decision else {
            let reason = blockedReason(for: decision, unreadable: gathered.unreadable)
            Diagnostics.warn(.package, "No base-game Program NCA to extract", [reason])
            report(LogLine(level: .warn, text: reason))
            return .blocked(reason)
        }
        Diagnostics.info(.package, "Base-game Program NCA chosen", [chosen.summary])
        let found = (url: chosen.container, scan: chosen.scan, member: chosen.member)
        guard let header = found.member.header else {
            return .failed("The Program NCA's header could not be read, so its sections cannot be located.")
        }

        let output = context.layout.builds
            .appendingPathComponent(context.jobID.uuidString, isDirectory: true)
            .appendingPathComponent("extract", isDirectory: true)
            .appendingPathComponent("ExeFS", isDirectory: true)
        // The extractor publishes `ExeFS` by renaming its staging folder, so only
        // the parent is created here.
        do {
            try FileManager.default.createDirectory(
                at: output.deletingLastPathComponent(), withIntermediateDirectories: true
            )
        } catch {
            return .failed("The extraction folder could not be created: \(error.localizedDescription)")
        }

        do {
            let token = context.cancellation
            let identity = try await Task.detached(priority: .userInitiated) {
                try KingCompatibilityPreflight.readIdentity(
                    package: found.url, scan: found.scan, member: found.member, keys: keys,
                    isCancelled: { token.isCancelled }
                )
            }.value
            Diagnostics.info(.package, "Selected application version verified", [identity.summary])
            report(LogLine(level: .good, text: "Selected application version verified: \(identity.summary). "
                + "The CNMT Program content SHA-256 and size match the actual selected NCA."))
            let result = try await Task.detached(priority: .userInitiated) {
                try ExeFSExtractor.extract(
                    package: found.url,
                    scan: found.scan,
                    member: found.member,
                    header: header,
                    keys: keys,
                    output: output,
                    isCancelled: { token.isCancelled }
                )
            }.value

            let preflight = try KingCompatibilityPreflight.verify(
                identity: identity, exefs: output, extractedFiles: result.files.map { $0.name }
            )
            Diagnostics.info(.package, "King compatibility preflight passed", [preflight.summary])
            report(LogLine(level: .good, text: "King compatibility preflight passed: \(preflight.summary)."))

            // One line per step, and only for steps that ran. The order is the
            // proof: a later line is never printed if an earlier step failed.
            for step in result.steps {
                Diagnostics.info(.exefs, "\(step.title): \(step.detail)")
                report(LogLine(level: .good, text: "\(step.title): \(step.detail)"))
            }
            // One event per file, in the *detailed* log as well as on the screen.
            //
            // This is the gap that made a diagnostics report unable to say which modules
            // were extracted: the six file names went through the screen's log only, and
            // the report is built from the events file. The file list is the input the
            // rewrite stage needs, so it has to survive into the artifact people attach.
            for file in result.files {
                Diagnostics.info(.exefs, "ExeFS/\(file.name)", [
                    "\(ByteText.string(Int64(file.bytes)))",
                    "SHA-256 \(file.sha256)"
                ])
                report(LogLine(
                    level: .info,
                    text: "  ExeFS/\(file.name) — \(ByteText.string(Int64(file.bytes))), "
                        + "SHA-256 \(file.sha256.prefix(16))…"
                ))
            }

            // The build ID the module reports, recorded on the game. This is the fact a
            // per-game patch is looked up by, and it is only knowable from the decrypted
            // ExeFS — never from a file name.
            if let buildID = result.moduleBuildID {
                Diagnostics.info(.exefs, "The main module's build ID", [buildID])
                context.recordGameFacts(GameFacts(moduleBuildID: buildID))
            } else if let problem = result.moduleProblem {
                Diagnostics.warn(.exefs, "No module build ID could be read", [problem])
                report(LogLine(level: .warn, text: "  No module build ID: \(problem)"))
            }

            return .done(
                "ExeFS extracted from \(result.packageName): \(result.files.count) file(s), "
                    + "\(ByteText.string(Int64(result.totalBytes))). Section 0 decrypted with \(result.keyLabel) "
                    + "using \(result.cipher) (the header declared \(result.declaredEncryption)); the master hash "
                    + "matched and all \(result.dataBlocks) data block(s) matched their own SHA-256; every written "
                    + "file was then read back and matched."
                    + (result.moduleBuildID.map { " The main module is build \($0)." } ?? "")
                    + (result.moduleProblem.map { " No module build ID: \($0)" } ?? "")
                    + " King compatibility preflight passed: \(preflight.summary)."
            )
        } catch let error as KingCompatibilityPreflight.Refusal {
            Diagnostics.warn(.package, "King compatibility preflight refused", [error.localizedDescription])
            report(LogLine(level: .bad, text: error.localizedDescription))
            return .blocked(error.localizedDescription)
        } catch let error as ExeFSExtractor.Error {
            return .failed(error.localizedDescription)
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

    // MARK: - RomFS

    /// Real work: decrypt the Program NCA's RomFS and write the game's files out.
    ///
    /// This is the section that holds the game's data, and it is verified the way
    /// RomFS actually verifies: the IVFC chain, where each level's data is covered
    /// by the hash table at the level above it and the master hash covers level 0,
    /// and where the final short block is hashed zero-padded rather than short.
    /// Nothing is written until every level has passed.
    ///
    /// The output is transactional: files go into a staging folder beside the
    /// published one, each file is read back in bounded pieces, a manifest is
    /// written and checked, and only then is the staging folder moved into place.
    /// A run that fails or is stopped leaves any previous successful extraction
    /// exactly as it was, and a folder without a manifest is never mistaken for a
    /// finished one.
    ///
    /// The section is never held in memory: a RomFS can be tens of gigabytes and
    /// the phone has 8 GB shared with everything else.
    private static func romfsStage(context: Context, report: Reporter) async -> StageOutcome {
        guard let keys = loadKeys(context: context, report: report) else {
            Diagnostics.error(.keys, "RomFS needs prod.keys and none could be loaded")
            return .blocked(
                "No usable prod.keys is stored, so no NCA can be decrypted. Import your own key file in Settings."
            )
        }
        Diagnostics.debug(.keys, "prod.keys loaded for the RomFS stage")

        let folder = context.layout.folder(for: context.game)
        let files = PackageInspector.scan(folder: folder)
        guard !files.isEmpty else {
            Diagnostics.error(.package, "No files are in the game's folder")
            return .failed("No files are in this game's folder. Import the game's packages again.")
        }

        let gathered = await programCandidates(folder: folder, files: files, keys: keys)
        for line in gathered.log { Diagnostics.info(.package, line) }
        let decision = ProgramSelector.decide(gathered.candidates)
        guard case .base(let chosen) = decision else {
            let reason = blockedReason(for: decision, unreadable: gathered.unreadable)
            Diagnostics.error(.package, "No base-game Program NCA to extract", [reason])
            return .blocked(reason)
        }
        Diagnostics.info(.package, "Base-game Program NCA chosen", [chosen.summary])
        let found = (url: chosen.container, scan: chosen.scan, member: chosen.member)
        guard let header = found.member.header else {
            Diagnostics.error(.crypto, "The Program NCA's header could not be read")
            return .failed("The Program NCA's header could not be read, so its sections cannot be located.")
        }
        Diagnostics.info(.crypto, "Program NCA chosen: \(found.member.name)", [
            "container \(found.url.lastPathComponent)",
            "offset \(found.member.absoluteOffset) size \(found.member.size)",
            "title \(String(format: "%016llx", header.programId))",
            "master key rev \(String(format: "%02x", header.masterKeyRevision))",
            "key area index \(header.keyAreaEncryptionKeyIndex)",
            "rights id \(header.hasRightsId ? "present" : "none")"
        ])

        let extractFolder = context.layout.builds
            .appendingPathComponent(context.jobID.uuidString, isDirectory: true)
            .appendingPathComponent("extract", isDirectory: true)
        let output = extractFolder.appendingPathComponent("RomFS", isDirectory: true)
        // The extractor publishes `RomFS` by renaming its staging folder, so only
        // the parent is created here. Creating `RomFS` itself would leave an empty
        // folder behind on a failed run.
        do {
            try FileManager.default.createDirectory(at: extractFolder, withIntermediateDirectories: true)
        } catch {
            return .failed("The extraction folder could not be created: \(error.localizedDescription)")
        }

        report(LogLine(
            level: .info,
            text: "Program NCA \(found.member.name) in \(found.url.lastPathComponent), "
                + "\(String(format: "%016llx", header.programId)), master key rev "
                + "\(String(format: "%02x", header.masterKeyRevision))"
        ))

        do {
            let token = context.cancellation
            let result = try await Task.detached(priority: .userInitiated) {
                try RomFSExtractor.extract(
                    package: found.url,
                    scan: found.scan,
                    member: found.member,
                    header: header,
                    keys: keys,
                    output: output,
                    isCancelled: { token.isCancelled }
                )
            }.value

            for step in result.steps {
                Diagnostics.info(.romfs, "\(step.title): \(step.detail)")
                report(LogLine(level: .good, text: "\(step.title): \(step.detail)"))
            }
            Diagnostics.info(.romfs, "RomFS extraction finished", [
                "section \(result.sectionIndex)",
                "cipher \(result.cipher) (declared \(result.declaredEncryption))",
                "key \(result.keyLabel)",
                "files \(result.files.count)",
                "bytes \(result.totalBytes)",
                "IVFC blocks \(result.ivfcBlocksVerified), bytes \(result.ivfcBytesVerified)",
                "written \(result.extractedFiles), reused \(result.reusedFiles)",
                "manifest \(result.manifestPath)"
            ])
            for file in result.files.prefix(40) {
                report(LogLine(
                    level: .info,
                    text: "  RomFS/\(file.path) — \(ByteText.string(Int64(file.bytes))), "
                        + "SHA-256 \(file.sha256.prefix(16))…"
                ))
            }
            // Every file in the detailed log, not just the first forty: a read-back
            // failure names a path, and the path has to be findable.
            for (index, file) in result.files.enumerated() {
                Diagnostics.recorder?.recordSampled(
                    .romfs, .trace,
                    "RomFS/\(file.path) \(file.bytes) byte(s) sha256 \(file.sha256)",
                    index: index
                )
            }
            if result.files.count > 40 {
                Diagnostics.info(.romfs, "RomFS files not shown on screen",
                                 ["\(result.files.count - 40) more; every one is in this log at TRACE"])
                report(LogLine(level: .info, text: "  … and \(result.files.count - 40) more file(s)"))
            }

            if result.alreadyComplete {
                return .done(
                    "RomFS was already extracted and verified: \(result.files.count) file(s), "
                        + "\(ByteText.string(Int64(result.totalBytes))), and every file still matches the "
                        + "manifest. Nothing was rewritten. The manifest is at \(result.manifestPath)."
                )
            }

            return .done(
                "RomFS extracted from \(result.packageName): \(result.files.count) file(s), "
                    + "\(ByteText.string(Int64(result.totalBytes)))"
                    + (result.reusedFiles > 0 ? " (\(result.reusedFiles) reused from an earlier run)" : "")
                    + ". Section \(result.sectionIndex) decrypted with \(result.keyLabel) using \(result.cipher) "
                    + "(the header declared \(result.declaredEncryption)); all \(result.ivfcBlocksVerified) IVFC "
                    + "block(s) over \(ByteText.string(Int64(clamping: result.ivfcBytesVerified))) matched, and every "
                    + "written file was read back and matched. Updates are not merged yet, so this is the base "
                    + "game's data. The manifest is at \(result.manifestPath)."
            )
        } catch let error as RomFSExtractor.Error {
            // A cancellation is reported as a failure with its own wording: what was
            // written is kept and the next run resumes from it.
            Diagnostics.error(.romfs, "RomFS extraction failed", error)
            return .failed(error.localizedDescription)
        } catch let error as IVFC.Error {
            Diagnostics.error(.ivfc, "The RomFS section did not verify", error)
            return .failed("The RomFS section did not verify: \(error.localizedDescription)")
        } catch let error as RomFS.Error {
            Diagnostics.error(.romfs, "The RomFS filesystem is not usable", error)
            return .failed("The RomFS filesystem is not usable: \(error.localizedDescription)")
        } catch let error as SectionReader.Error {
            Diagnostics.error(.crypto, "The RomFS section could not be read", error)
            switch error {
            case .unsupportedEncryption:
                // A capability this project does not have, not damaged content. The
                // patched update formats (BKTR and later) are not built yet, so the
                // stage is blocked with that reason rather than failed as though the
                // dump or the keys were wrong.
                return .blocked(
                    error.localizedDescription
                        + " That is a section this project cannot read yet rather than a bad dump or a "
                        + "missing key: the base game's data still extracts on its own, and an update's "
                        + "patch data is not merged."
                )
            default:
                return .failed("The RomFS section could not be read: \(error.localizedDescription)")
            }
        } catch let error as NCADecryptor.Error {
            Diagnostics.error(.crypto, "The RomFS section key could not be derived", error)
            switch error {
            case .missingKeys:
                return .blocked(error.localizedDescription)
            case .noTicket:
                return .blocked(
                    error.localizedDescription
                        + " A rights-ID NCA needs the ticket from the same container; without it the section "
                        + "key cannot be derived, which is a missing input rather than damaged content."
                )
            default:
                return .failed(error.localizedDescription)
            }
        } catch {
            return .failed("Extraction failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Choosing a Program NCA

    /// Every container in the game's folder that holds a Program NCA, with the title
    /// each one reports.
    ///
    /// The scan reads headers, not names, and every container is read rather than the
    /// first that answers: a folder holding a base game and its update has two Program
    /// NCAs, and which one is usable is a question only their Program IDs can answer.
    private static func programCandidates(
        folder: URL,
        files: [GameFile],
        keys: KeySet
    ) async -> (candidates: [ProgramSelector.Candidate], unreadable: [String], log: [String]) {
        var candidates: [ProgramSelector.Candidate] = []
        var unreadable: [String] = []
        var log: [String] = []

        for file in files {
            let url = folder.appendingPathComponent(file.relativePath)
            guard let scan = try? await Task.detached(priority: .userInitiated, operation: {
                try PackageScanner.scan(url: url, keys: keys)
            }).value else {
                unreadable.append(file.relativePath)
                continue
            }
            log.append("\(file.relativePath): \(scan.ncas.count) NCA(s), "
                + "program \(scan.programNCA?.name ?? "none")")
            // A container can list more than one Program NCA; each is its own candidate,
            // so a container holding a base and a patch NCA cannot hide either.
            for member in scan.ncas where member.header?.contentType == .program {
                guard let programID = member.header?.programId else { continue }
                candidates.append(ProgramSelector.Candidate(
                    containerName: file.relativePath,
                    programID: programID,
                    kind: ProgramTitle.kind(of: programID),
                    container: url,
                    scan: scan,
                    member: member
                ))
            }
        }
        return (candidates, unreadable, log)
    }

    /// What to tell the user when no base game can be extracted, and why.
    ///
    /// Each case names a different problem, because they need different actions: an
    /// update-only folder needs the base game imported, two base games need one of them
    /// removed, and a folder with nothing recognisable needs a different file.
    ///
    /// The wording lives beside the decision that produces it, in
    /// `ProgramSelector.blockedReason`, so the messages can be tested without a package.
    static func blockedReason(
        for decision: ProgramSelector.Decision,
        unreadable: [String] = []
    ) -> String {
        ProgramSelector.blockedReason(for: decision, unreadable: unreadable)
    }

    // MARK: - Stage 6: rewriting the modules

    /// Rewrites the game's own code so it can run on an Apple chip.
    ///
    /// **This is not upstream's `patch_nso.py`.** That is 2,069 lines of Python over the
    /// Capstone disassembler, and an iOS app can run neither. `NSORewriter` is a Swift
    /// rewriter for the instruction classes whose encoding is fixed enough to recognise
    /// without a decoder, and it says which classes it changed and which it only counted.
    /// Both halves of that are in the note this stage returns, so a build never reads as
    /// "the module is ready" when part of it is not.
    ///
    /// What it writes is the pair `dm/ios/tools/gen_embed.py` reads — `<name>.patched.bin`
    /// and `<name>.fixups.tsv` — so a module this produces can be embedded by upstream's
    /// own toolchain unchanged.
    private static func rewriteStage(context: Context, report: Reporter) async -> StageOutcome {
        let buildFolder = context.layout.builds
            .appendingPathComponent(context.jobID.uuidString, isDirectory: true)
        let exefs = buildFolder.appendingPathComponent("extract", isDirectory: true)
            .appendingPathComponent("ExeFS", isDirectory: true)
        let output = buildFolder.appendingPathComponent("rewrite", isDirectory: true)

        let manager = FileManager.default
        guard manager.fileExists(atPath: exefs.path) else {
            Diagnostics.error(.rewrite, "No extracted ExeFS to rewrite", [exefs.path])
            return .blocked(
                "There is no extracted ExeFS to rewrite. Run the module extraction stage first: the "
                    + "rewriter works on the files it published, so a folder without them cannot be "
                    + "rewritten."
            )
        }

        // The modules a game's own executable is made of. `subsdk*` are the GPU drivers,
        // which the host replaces rather than runs, and `main.npdm` is metadata rather
        // than code — rewriting either would be work with nothing to show for it.
        let candidates = ["main", "rtld", "sdk"]
        let present = candidates.filter { manager.fileExists(atPath: exefs.appendingPathComponent($0).path) }
        guard !present.isEmpty else {
            Diagnostics.error(.rewrite, "The ExeFS holds none of the modules a rewrite applies to")
            return .failed(
                "The ExeFS holds no file named main, rtld or sdk, so there is nothing to rewrite. "
                    + "The extraction may not have completed."
            )
        }

        do {
            try manager.createDirectory(at: output, withIntermediateDirectories: true)
        } catch {
            return .failed("The rewrite folder could not be created: \(error.localizedDescription)")
        }

        var rewritten: [(name: String, result: NSORewriter.Result)] = []
        var skipped: [(name: String, why: String)] = []

        for name in present {
            let url = exefs.appendingPathComponent(name)
            let module: NSO.Module
            do {
                module = try NSO.load(url: url)
            } catch {
                // A module this cannot read is reported and skipped, not a failed build:
                // the others are still worth rewriting, and the note says which one was
                // left alone and why.
                Diagnostics.warn(.rewrite, "\(name) was not rewritten", [error.localizedDescription])
                skipped.append((name, error.localizedDescription))
                continue
            }

            if context.cancellation.isCancelled {
                return .failed("The build was stopped before the module rewrite finished.")
            }

            do {
                let result = try NSORewriter.rewrite(module: module, name: name)
                try Data(result.patched).write(to: output.appendingPathComponent("\(name).patched.bin"))
                try Data(result.fixups.utf8).write(to: output.appendingPathComponent("\(name).fixups.tsv"))
                rewritten.append((name, result))

                Diagnostics.info(.rewrite, "\(name) rewritten", [
                    "build \(module.header.buildID)",
                    "image \(result.image.count) byte(s), file \(result.patched.count) byte(s)",
                    "text ends at 0x\(String(result.textEnd, radix: 16))",
                    "patch area at 0x\(String(result.patchOffset, radix: 16))",
                    "exclusive accesses given ordering \(result.rewrites.count)",
                    "already ordered \(result.alreadyOrdered)"
                ])
                for outstanding in result.outstanding {
                    Diagnostics.warn(.rewrite, "\(name): \(outstanding.kind) left for the host", [
                        "\(outstanding.count) site(s)",
                        "first at " + outstanding.firstOffsets.map { "0x" + String($0, radix: 16) }.joined(separator: ", ")
                    ])
                }
            } catch {
                Diagnostics.error(.rewrite, "\(name) could not be rewritten", error)
                skipped.append((name, error.localizedDescription))
            }
        }

        guard !rewritten.isEmpty else {
            let why = skipped.map { "\($0.name): \($0.why)" }.joined(separator: " ")
            return .failed("No module could be rewritten. \(why)")
        }

        let changes = rewritten.reduce(0) { $0 + $1.result.rewrites.count }
        let outstanding = rewritten.flatMap { entry in
            entry.result.outstanding.map { "\(entry.name): \($0.count) \($0.kind)" }
        }
        for entry in rewritten {
            report(LogLine(
                level: entry.result.rewrites.isEmpty ? .warn : .good,
                text: "  \(entry.name).patched.bin — \(entry.result.rewrites.count) instruction(s) changed, "
                    + "\(entry.result.alreadyOrdered) already ordered, patch area at "
                    + "0x\(String(entry.result.patchOffset, radix: 16))"
            ))
        }
        for entry in skipped {
            report(LogLine(level: .warn, text: "  \(entry.name) was not rewritten: \(entry.why)"))
        }

        // The stage is done when it has produced its files, and the note says exactly
        // what it did and what it left. It does not claim the modules are ready to run:
        // the sites it counted need a host that answers them, which the app now carries.
        let modulesText = rewritten.map { "\($0.name).patched.bin" }.joined(separator: ", ")
        let alreadyOrdered = rewritten.reduce(0) { $0 + $1.result.alreadyOrdered }
        let outstandingText: String
        if outstanding.isEmpty {
            outstandingText = "Every site this class of rewrite covers was handled. "
        } else {
            outstandingText = "Left for the host, counted rather than changed: "
                + outstanding.joined(separator: "; ") + ". "
        }
        let skippedText: String
        if skipped.isEmpty {
            skippedText = ""
        } else {
            skippedText = "Not rewritten: " + skipped.map { $0.name }.joined(separator: ", ") + ". "
        }
        let note = [
            "Rewrote \(rewritten.count) module(s) into \(output.lastPathComponent)/ as ",
            modulesText,
            " with a .fixups.tsv beside each, in the layout `gen_embed.py` reads. ",
            "\(changes) exclusive access instruction(s) were given acquire/release ordering, which is ",
            "what Apple's cores need and the Switch's did not; \(alreadyOrdered) already had it. ",
            outstandingText,
            skippedText,
            "This is not upstream's `patch_nso.py`: that is 2,069 lines over a disassembler this app ",
            "cannot run, and the sites above are the difference. The host is in the app, but nothing yet ",
            "loads these modules into it."
        ].joined()

        Diagnostics.info(.rewrite, "Rewrite finished", [
            "modules \(rewritten.map { $0.name }.joined(separator: ", "))",
            "instructions changed \(changes)",
            "sites left for the host \(outstanding.count)"
        ])
        return .done(note)
    }

    // MARK: - Stage 7: the shaders

    /// The most of one file the shader scan reads into memory.
    ///
    /// A shader container is kilobytes to a few megabytes, and the largest module a game
    /// ships is tens. Reading a multi-gigabyte RomFS file whole would be the allocation that
    /// gets the app killed on a phone, so a file past this is reported as not scanned rather
    /// than read.
    static let maxShaderInputBytes = 64 * 1024 * 1024

    /// How much of the RomFS the scan reads in total, across all its files.
    ///
    /// The ExeFS is always scanned whole: it is tens of megabytes and it is where a game's
    /// own code, and most of its shaders, live. A RomFS can be fifteen gigabytes, so its
    /// files are read in path order until this budget is spent and the note says how many
    /// were read and how many were not. A budget that ran out is a measurement, not a
    /// silent miss.
    static let maxShaderRomFSBytes = 512 * 1024 * 1024

    /// Real work: find the game's shader programs and package them for translation.
    ///
    /// **What is built, and what is not.** The extraction half is here: the game's own bytes
    /// are scanned for shader programs, each one's control section is paired with its code
    /// area, and the `BTCDBTCD` packages, `shader_map.tsv` and `shader_facts.tsv` that
    /// `dmsh_build.py` reads are written and then read back. The translation half is not
    /// built, and this returns `.blocked` with the split it produced rather than a `.done`
    /// it did not earn: NVN machine code to Metal Shading Language is what upstream does
    /// with `dmsh_xlate`, a committed .NET NativeAOT binary built from Ryujinx's shader
    /// compiler, and an iOS app can neither exec it nor link a C# compiler.
    private static func splitStage(context: Context, report: Reporter) async -> StageOutcome {
        let buildFolder = context.layout.builds
            .appendingPathComponent(context.jobID.uuidString, isDirectory: true)
        let extract = buildFolder.appendingPathComponent("extract", isDirectory: true)
        let exefs = extract.appendingPathComponent("ExeFS", isDirectory: true)
        let romfs = extract.appendingPathComponent("RomFS", isDirectory: true)
        let output = buildFolder.appendingPathComponent("shaders", isDirectory: true)

        let manager = FileManager.default
        guard manager.fileExists(atPath: exefs.path) else {
            Diagnostics.warn(.split, "No extracted ExeFS to scan for shaders", [exefs.path])
            return .skipped(
                "There is no extracted ExeFS to scan for shaders, so this stage had nothing to do. The "
                    + "build continues rather than stopping here."
            )
        }

        var inputs: [ShaderSplitter.Input] = []
        var notScanned: [String] = []
        var romfsScanned = 0
        var romfsBytes = 0
        var romfsNotRead = 0

        /// Reads one file, or records why it was not read. Nothing here is allowed to fail the
        /// stage: a file that cannot be read is one file's worth of shaders missing, and the
        /// note says so.
        func add(_ url: URL, label: String) {
            let attributes = (try? manager.attributesOfItem(atPath: url.path)) ?? [:]
            let size = (attributes[.size] as? NSNumber)?.intValue ?? 0
            guard size > 0 else { return }
            guard size <= maxShaderInputBytes else {
                notScanned.append("\(label): \(ByteText.string(Int64(size))), past the "
                    + "\(ByteText.string(Int64(maxShaderInputBytes))) this reads")
                return
            }
            guard let data = try? Data(contentsOf: url) else {
                notScanned.append("\(label): could not be read")
                return
            }
            inputs.append(ShaderSplitter.Input(label: label, bytes: [UInt8](data)))
        }

        // The ExeFS first and whole: a game's own code is small and it is where its shaders
        // usually are.
        let modules = ((try? manager.contentsOfDirectory(atPath: exefs.path)) ?? []).sorted()
        for name in modules {
            add(exefs.appendingPathComponent(name), label: name)
        }

        // Then the RomFS, in path order, until its budget is spent. Its files sit under
        // `files/`, which is where `RomFSExtractor` publishes them and where
        // `GameDataArchive` reads them back from.
        let extraction = try? RomFSExtractor.loadManifest(at: romfs)
        if let extraction {
            let root = romfs.appendingPathComponent(RomFSExtractor.filesFolderName, isDirectory: true)
            for file in extraction.files {
                if romfsBytes >= maxShaderRomFSBytes {
                    romfsNotRead += 1
                    continue
                }
                romfsScanned += 1
                romfsBytes += file.bytes
                add(root.appendingPathComponent(file.path), label: "RomFS/\(file.path)")
            }
        }

        Diagnostics.info(.split, "Files to scan for shaders", [
            "ExeFS \(modules.count) file(s)",
            "RomFS \(romfsScanned) scanned of \(romfsScanned + romfsNotRead), "
                + "\(ByteText.string(Int64(romfsBytes)))",
            "not scanned \(notScanned.count)"
        ])
        for line in notScanned.prefix(20) { Diagnostics.warn(.split, line) }
        report(LogLine(level: .info, text: "Scanning \(inputs.count) file(s) for shader programs."))

        var scan = ShaderSplitter.Scan()
        for input in inputs {
            if context.cancellation.isCancelled {
                return .failed("The build was stopped before the shader scan finished.")
            }
            ShaderSplitter.scan(input, into: &scan)
        }
        Diagnostics.info(.split, "Scan finished", [
            "shaders \(scan.shaders.count)",
            "compute answers \(scan.facts.count)",
            "conflicts \(scan.conflicts.count)",
            "refusals \(scan.refusals.count)"
        ])

        let produced: ShaderSplitter.Output
        do {
            produced = try ShaderSplitter.output(from: scan) { ShaderSplitter.groupName(for: $0) }
        } catch let failure as ShaderSplitter.Failure {
            // A game with no shader program in any container this reads is **skipped, not
            // blocked**: the stage has nothing to do, and stopping the whole run for that
            // would mean a game whose shaders are somewhere else could never be packaged at
            // all. The reason is carried in the note, and the run goes on.
            Diagnostics.warn(.split, "No shader program to package", [failure.localizedDescription])
            return .skipped(failure.localizedDescription
                + " The build continues: this stage had nothing to package, and stopping here would "
                + "keep the rest of the pipeline from ever running.")
        } catch {
            Diagnostics.error(.split, "The shaders could not be packaged", error)
            return .failed(error.localizedDescription)
        }

        do {
            try manager.createDirectory(at: output, withIntermediateDirectories: true)
            for package in produced.packages {
                try Data(package.bytes).write(
                    to: output.appendingPathComponent(package.name), options: .atomic
                )
            }
            try Data(produced.map.utf8).write(
                to: output.appendingPathComponent("shader_map.tsv"), options: .atomic
            )
            try Data(produced.facts.utf8).write(
                to: output.appendingPathComponent("shader_facts.tsv"), options: .atomic
            )
        } catch {
            Diagnostics.error(.split, "The split shaders could not be written", error)
            return .failed("The split shaders could not be written: \(error.localizedDescription)")
        }

        // Read every package back the way stage 8 will: parse its records and check that the
        // map names exactly the keys the package holds. A package written but unreadable is
        // worse than none, because the next stage would translate from a file it cannot parse
        // — and a record is found by its key, so a key the map does not name is a shader no
        // stage will ever ask for.
        let mapRows: [ShaderPackage.MapRow]
        do {
            mapRows = try ShaderPackage.map(from: produced.map)
        } catch {
            Diagnostics.error(.split, "The shader map does not read back", error)
            return .failed("The shader map was written and does not read back: \(error.localizedDescription)")
        }
        var verified = 0
        for package in produced.packages {
            let url = output.appendingPathComponent(package.name)
            let records: [ShaderPackage.Record]
            do { records = try ShaderPackage.records(in: [UInt8](try Data(contentsOf: url))) }
            catch {
                Diagnostics.error(.split, "\(package.name) does not read back", error)
                return .failed("The shader package \(package.name) was written and does not read back: "
                    + error.localizedDescription)
            }
            let expected = Set(mapRows.filter { $0.package == package.name }.map { $0.key })
            let actual = Set(records.map { $0.key })
            guard expected == actual else {
                return .failed(
                    "The shader package \(package.name) holds \(actual.count) record(s) and the map "
                        + "names \(expected.count) for it, so the two disagree about what is in it."
                )
            }
            verified += records.count
            report(LogLine(
                level: .good,
                text: "  \(package.name) — \(records.count) record(s), \(ByteText.string(Int64(package.bytes.count))), "
                    + "read back and matched against the map"
            ))
        }

        let stagesText = ShaderSplitter.Stage.allCases
            .compactMap { stage -> String? in
                guard let count = produced.perStage[stage], count > 0 else { return nil }
                return "\(count) \(stage.label)"
            }
            .joined(separator: ", ")
        for line in produced.refusals.prefix(10) { Diagnostics.warn(.split, line) }
        for line in produced.skipped { Diagnostics.warn(.split, line) }

        Diagnostics.info(.split, "Split finished", [
            "shaders \(produced.count)",
            "packages \(produced.packages.map { "\($0.name) (\($0.bytes.count) bytes)" }.joined(separator: ", "))",
            "verified records \(verified)",
            "stages \(stagesText)"
        ])

        let readBack = "\(verified) record(s) over \(produced.packages.count) package(s) were read back "
            + "and every key matched the map"
        let romfsText = romfsNotRead > 0
            ? " The RomFS budget ran out with \(romfsNotRead) file(s) not read, so a shader kept only "
                + "in one of those is not in this package set."
            : ""

        return .done(
            "Split \(produced.count) shader program(s) into \(produced.packages.count) package(s) in "
                + "\(output.lastPathComponent)/"
                + (stagesText.isEmpty ? "" : " (\(stagesText))")
                + ", with shader_map.tsv and shader_facts.tsv beside them; \(readBack)."
                + romfsText
                + " **These are not translated.** Turning NVN machine code into Metal Shading Language "
                + "is what upstream does with `dmsh_xlate`, a committed .NET NativeAOT binary built from "
                + "Ryujinx's shader compiler; an iOS app cannot exec another program, and that compiler "
                + "is C#/.NET rather than anything this app can link. So the game's shaders are found and "
                + "packaged here, and none of them is MSL: stage 8 compiles its own self-test program, and "
                + "the app that comes out of stage 10 will not render the game. The pipeline runs on "
                + "because a build that stopped here would never produce an IPA at all."
        )
    }

    // MARK: - The template the game's code goes into

    /// What the bundle offers as a template, and what to say when it offers nothing usable.
    enum Template {
        /// A file whose header is `MH_EXECUTE`: the game's code can be written into it.
        case executable(URL)
        /// The bundle's own executable, which an installer relabelled as `MH_DYLIB`. Its bytes
        /// are a program's — it holds `LC_MAIN` and the reservation — so the header field is
        /// the installer's change and `MachO.asExecutable` undoes it. `bytes` is the whole
        /// file, already read and already proved to parse as an executable.
        case recovered(URL, bytes: [UInt8], from: UInt32)
        /// Nothing in the bundle is usable. `candidate` is the file the bundle *names* as its
        /// executable and `found` is the type that file really has, so a refusal can say what
        /// it is looking at instead of that it found nothing.
        case none(candidate: URL?, found: UInt32?)
    }

    /// How many files beside the executable are examined before the search gives up.
    static let templateScanLimit = 64

    /// The file the game's code is written into.
    ///
    /// **Why this is not just `Bundle.main.executableURL`.** That is the right file on an
    /// ordinary install: it is the app's own `MH_EXECUTE`, and `ExecutableReservation.c` put
    /// compile-time capacity in its `__TEXT` for exactly this. It is **not** the right
    /// file on an install that runs the app as a library — LiveContainer and the other
    /// dylib-converting sideloaders rewrite the app's main binary into an `MH_DYLIB` and load
    /// it into their own process. `MachO.parse` refuses a dylib, and it should: a dylib is not
    /// a program and no game's code can be launched from one.
    ///
    /// So the bundle is searched for a file that *is* an executable before the stage gives up.
    /// An installer that converts the main binary may well leave the original beside it, and
    /// one `read` of a 32-byte header per file is a cheap way to find out. The search is one
    /// directory deep and bounded by `templateScanLimit`, because a bundle is not a filesystem.
    ///
    /// **The bundle is asked, not assumed.** A candidate must also carry the reservation,
    /// which `linkStage` checks next; that is what tells an executable the writer can use from
    /// one that merely happens to be `MH_EXECUTE`.
    static func locateTemplate() -> Template {
        let named = Bundle.main.executableURL
        let namedType = named.flatMap { MachO.fileType(ofFileAt: $0) }
        if let named, namedType == MachO.fileTypeExecute {
            return .executable(named)
        }

        let manager = FileManager.default
        // The bundle's own folder first, then one level inside it: an installer that converts
        // the main binary may move the original aside rather than delete it, and a copy one
        // folder down is still a copy this can use.
        var folders = [Bundle.main.bundleURL]
        for url in (try? manager.contentsOfDirectory(
            at: Bundle.main.bundleURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )) ?? [] {
            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            if isDirectory { folders.append(url) }
        }

        var examined = 0
        for folder in folders {
            let contents = (try? manager.contentsOfDirectory(
                at: folder,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            )) ?? []
            for url in contents.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                guard examined < templateScanLimit else { break }
                guard url != named else { continue }
                let isFile = (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile ?? false
                guard isFile else { continue }
                examined += 1
                guard MachO.fileType(ofFileAt: url) == MachO.fileTypeExecute else { continue }
                Diagnostics.warn(.macho, "The bundle names an executable it cannot use, and holds one it can", [
                    "the bundle's executable is \(namedType.map(MachO.fileTypeName) ?? "not a Mach-O")",
                    "using \(url.path) instead"
                ])
                return .executable(url)
            }
        }

        return rejectedTemplate(named: named, type: namedType, examined: examined)
    }

    /// The last resort before saying there is nothing to use: a file the bundle names as its
    /// executable whose bytes are a program's but whose header an installer relabelled.
    ///
    /// **This is not a guess.** `LC_MAIN` is written by a linker for a program and not for a
    /// library, and the relabelled file still holds it, along with the `__TEXT` reservation. So
    /// the three things are read, in this order, and the recovery is allowed only when all
    /// three hold: the header says `MH_DYLIB`, the file holds `LC_MAIN`, and the result parses
    /// and validates as an `MH_EXECUTE` that carries `__TEXT,__dmcode`. A real dylib fails the
    /// second, and a relabelled dylib that somehow passed it would fail the third.
    private static func rejectedTemplate(named: URL?, type: UInt32?, examined: Int) -> Template {
        guard let named, type == MachO.fileTypeDylib else {
            return .none(candidate: named, found: type)
        }
        guard let data = try? Data(contentsOf: named) else {
            return .none(candidate: named, found: type)
        }
        let bytes = [UInt8](data)
        guard !MachO.hasSideloadPatchBeyondFileType(bytes) else {
            Diagnostics.warn(.macho, "The bundle executable is a patched container copy", [
                "its MH_DYLIB header still contains loader mutations such as LC_ID_DYLIB, a TweakLoader dependency, "
                    + "or the reduced __PAGEZERO",
                "changing only the file type would create a malformed executable; install SwitchForge as an ordinary app "
                    + "before exporting a game IPA"
            ])
            return .none(candidate: named, found: type)
        }
        guard MachO.hasMainEntry(bytes) else {
            Diagnostics.warn(.macho, "The bundle's executable is a library, not a relabelled program", [
                "\(named.lastPathComponent) is \(MachO.fileTypeName(MachO.fileTypeDylib))",
                "no LC_MAIN, so its bytes are a library's and not a program's"
            ])
            return .none(candidate: named, found: type)
        }

        let recovered = MachO.asExecutable(bytes)
        do {
            let image = try MachO.parse(recovered, fileLength: UInt64(recovered.count))
            try MachO.validate(image, fileLength: UInt64(recovered.count))
            guard image.section("__TEXT", "__dmcode") != nil else {
                Diagnostics.warn(.macho, "The bundle's executable is a program, but not this project's template", [
                    "\(named.lastPathComponent) parses as MH_EXECUTE",
                    "it has no __TEXT,__dmcode, so ExecutableReservation.c was not linked into it"
                ])
                return .none(candidate: named, found: type)
            }
            Diagnostics.warn(.macho, "The bundle's executable is a program an installer relabelled", [
                "\(named.lastPathComponent) has file type \(MachO.fileTypeName(MachO.fileTypeDylib)) "
                    + "and holds LC_MAIN",
                "its header is read as MH_EXECUTE, changing no other byte",
                "it holds __TEXT,__dmcode, so the game's code has somewhere to go",
                "files examined beside it without finding an MH_EXECUTE: \(examined)"
            ])
            return .recovered(named, bytes: recovered, from: MachO.fileTypeDylib)
        } catch {
            Diagnostics.warn(.macho, "The bundle's executable cannot be read as a program", [
                error.localizedDescription
            ])
            return .none(candidate: named, found: type)
        }
    }

    /// Why no template could be used, in terms of what to do about it.
    ///
    /// **The dylib case is named separately on purpose.** It is not damage in the app and no
    /// change to this project fixes it: the install is the reason, and the remedy is to install
    /// the same IPA as an ordinary app. A stage that said "the executable could not be parsed"
    /// would send a person looking for a bug that is not there.
    static func noTemplateNote(_ template: Template) -> String {
        guard case .none(let candidate, let found) = template else { return "" }
        let name = candidate?.lastPathComponent ?? "the app's executable"
        let what = found.map(MachO.fileTypeName) ?? "not a Mach-O"

        var note = "There is no `MH_EXECUTE` in this app's bundle to write the game's code into: "
            + "\(name) is \(what). "
        let hasContainerPatch = candidate.flatMap { url -> Bool? in
            guard let data = try? Data(contentsOf: url) else { return nil }
            return MachO.hasSideloadPatchBeyondFileType([UInt8](data))
        } ?? false
        if found == MachO.fileTypeDylib {
            if hasContainerPatch {
                note += "This is a container-patched copy of the host executable: changing `MH_DYLIB` back to "
                    + "`MH_EXECUTE` would leave incompatible load commands and cannot produce a valid IPA. "
                    + "Run SwitchForge as an ordinary app (not inside LiveContainer or another dylib-converting "
                    + "container) and export the game again. "
            } else {
                note += "That is what an install that runs the app as a library looks like — LiveContainer "
                    + "and the other dylib-converting sideloaders rewrite an app's main binary into a "
                    + "`MH_DYLIB` and load it into their own process. A dylib is not a program, so there is "
                    + "nothing here for the game's code to be part of. Install the same IPA as an ordinary "
                    + "app (SideStore, AltStore, Feather, TrollStore) and run the build again: this stage "
                    + "needs the app's own executable, and that install has one. "
            }
        } else {
            note += "The template has to be an `MH_EXECUTE` with the `__TEXT,__dmcode` section "
                + "`ExecutableReservation.c` reserves. "
        }
        note += "The build continues, so the rest of the pipeline still produces an IPA — one that does "
            + "**not** carry the game's code."
        return note
    }

    /// The converter's link stage: same stage, with the NxNative artifacts as its input.
    static func linkConverterStage(context: Context, report: Reporter) async -> StageOutcome {
        await linkStage(context: context, report: report, requireIndexedPayload: true)
    }

    private static func linkStage(context: Context, report: Reporter, requireIndexedPayload: Bool = false) async -> StageOutcome {
        let buildFolder = context.layout.builds
            .appendingPathComponent(context.jobID.uuidString, isDirectory: true)
        let output = buildFolder.appendingPathComponent("linked", isDirectory: true)

        let manager = FileManager.default
        // Two rewriters write two ABI shapes: the converter stages the NxNative one (gate
        // records, key slots, page-rounded files) in `rewrite-nxnative/`, the legacy one in
        // `rewrite/`. The v3 index is built from the former's fields, so it is read first
        // when it is there, and a build with only the legacy output keeps the v1/v2 payload.
        let indexed = buildFolder.appendingPathComponent(NSORewriteArtifacts.directoryName, isDirectory: true)
        if requireIndexedPayload && !manager.fileExists(atPath: indexed.appendingPathComponent("main.fixups.tsv").path) {
            return .failed("The native producer did not publish an indexed main module. No game IPA was produced.")
        }
        let legacy = buildFolder.appendingPathComponent("rewrite", isDirectory: true)
        let rewrite = manager.fileExists(atPath: indexed.appendingPathComponent("main.fixups.tsv").path)
            ? indexed : legacy
        let modules = manager.fileExists(atPath: indexed.appendingPathComponent("main.fixups.tsv").path)
            ? NSORewriteArtifacts.moduleNames.filter {
                manager.fileExists(atPath: indexed.appendingPathComponent("\($0).fixups.tsv").path)
            }
            : ["main", "rtld", "sdk"].filter {
                manager.fileExists(atPath: legacy.appendingPathComponent("\($0).fixups.tsv").path)
            }
        guard !modules.isEmpty else {
            Diagnostics.warn(.macho, "No rewritten module to embed", [rewrite.path])
            return .skipped(
                "There is no rewritten module to embed, so the executable is left as it was linked. "
                    + "The build continues: the packaged app carries no game code, and saying so is "
                    + "better than stopping the pipeline before it can produce an IPA."
            )
        }

        // **A template that cannot be used skips the stage rather than failing it.** A `.failed`
        // here ends the run, so stage 10 never packages anything and the whole build produces no
        // IPA at all — for a reason that is about the install, not about the game. The stage
        // still refuses to pretend: it writes no executable and its note says the packaged app
        // does not carry the game's code.
        let templateChoice = locateTemplate()
        let template: URL
        switch templateChoice {
        case .executable(let url):
            template = url
        case .recovered(let url, _, _):
            template = url
        case .none:
            Diagnostics.warn(.macho, "No MH_EXECUTE in the bundle to use as a template")
            report(LogLine(level: .warn, text: "  " + noTemplateNote(templateChoice)))
            if requireIndexedPayload {
                return .failed("The converter has no usable executable template. No game IPA was produced.")
            }
            return .skipped(noTemplateNote(templateChoice))
        }

        let plan: EmbedPlanner.Plan
        do {
            plan = try EmbedPlanner.read(folder: rewrite, modules: modules)
        } catch {
            // A rewrite that does not describe a layout is a fact about the modules, and a
            // `.failed` here would stop the run before stage 10 could package anything. The
            // stage says what is wrong and leaves the game's code out, which is what its note
            // then records.
            Diagnostics.error(.macho, "The rewritten modules do not describe a placeable layout", error)
            report(LogLine(level: .warn, text: "  " + error.localizedDescription))
            if requireIndexedPayload {
                return .failed("The native producer output cannot be indexed: \(error.localizedDescription) No game IPA was produced.")
            }
            return .skipped(
                "The rewritten modules do not describe a placeable layout, so the game's code is **not** in "
                    + "this build: \(error.localizedDescription) The build continues so the rest of the "
                    + "pipeline still produces an IPA."
            )
        }

        for module in plan.modules {
            Diagnostics.info(.macho, "\(module.name) planned", [
                "build \(module.buildID)",
                "text ends at 0x\(String(module.textEnd, radix: 16))",
                "patch area at \(module.layout?.patchDelta.description ?? String(module.patchOffset))",
                "sections \(module.sectionList.joined(separator: ", "))",
                "reserves \(module.reservedBytes) byte(s)"
            ])
        }

        let templateBytes: [UInt8]
        let templateImage: MachO.Image
        do {
            // A recovered template is the bytes the search already read, with its header field
            // corrected. Reading the file again would give the relabelled bytes back.
            if case .recovered(_, let bytes, _) = templateChoice {
                templateBytes = bytes
            } else {
                templateBytes = [UInt8](try Data(contentsOf: template))
            }
            templateImage = try MachO.parse(templateBytes, fileLength: UInt64(templateBytes.count))
            try MachO.validate(templateImage, fileLength: UInt64(templateBytes.count))
        } catch {
            // Also a skip, and for the same reason: a template this cannot read is a fact about
            // the file, and stopping the run for it would deny every later stage its chance.
            Diagnostics.error(.macho, "The template executable could not be read", error)
            report(LogLine(level: .warn, text: "  \(template.lastPathComponent) could not be parsed."))
            if requireIndexedPayload {
                return .failed("The converter template is invalid: \(error.localizedDescription) No game IPA was produced.")
            }
            return .skipped(
                "The template executable \(template.lastPathComponent) could not be parsed: "
                    + "\(error.localizedDescription) The game's code is **not** in this build, and the "
                    + "build continues so the rest of the pipeline still produces an IPA."
            )
        }

        guard let reserved = templateImage.section("__TEXT", "__dmcode") else {
            if requireIndexedPayload {
                return .failed("The converter template has no signed __TEXT,__dmcode reservation. No game IPA was produced.")
            }
            return .skipped(
                "The template executable has no __TEXT,__dmcode section, so there is nowhere to write the "
                    + "game's code. That section is reserved at link time by ExecutableReservation.c, so this "
                    + "build's executable was linked without it. The game's code is **not** in this app, and "
                    + "the build continues so the rest of the pipeline still produces an IPA."
            )
        }

        let embedded: EmbedPlanner.Embedding
        do {
            embedded = try EmbedPlanner.embed(for: plan)
        } catch {
            Diagnostics.error(.macho, "The module layout could not be indexed", error)
            return .failed(
                "The game's modules could not be indexed inside __TEXT,__dmcode: "
                    + "\(error.localizedDescription) Nothing was written."
            )
        }
        if requireIndexedPayload && embedded.version != 3 {
            return .failed("The native producer output did not preserve the v3 indexed layout. No game IPA was produced.")
        }
        let payload = embedded.payload
        let gateSection = templateImage.section("__TEXT", "__dmmeta")
        if embedded.version == 3 && gateSection == nil {
            if requireIndexedPayload {
                return .failed("The converter template has no signed __TEXT,__dmmeta gate reservation. No game IPA was produced.")
            }
            return .skipped(
                "The template executable has no __TEXT,__dmmeta section, so the gate table a v3 index needs has "
                    + "nowhere to go. That section is reserved at link time by ExecutableReservation.c. The game's "
                    + "code is **not** in this app, and the build continues so the rest of the pipeline still "
                    + "produces an IPA."
            )
        }
        // **Trailing zeros are trimmed.** The section this is written into is a reservation of
        // zeros in the template, so writing N bytes and leaving the rest alone produces exactly
        // the same section as writing N plus a tail of zeros. A module's bss is the tail of its
        // payload, and Balatro's is 277 MB of zeros: carrying them as file bytes made a 5.4 MB
        // module refuse to fit any sane reservation. What is written is what is not already
        // there, and the log records both sizes.
        var writable = payload
        while let last = writable.last, last == 0 { writable.removeLast() }
        Diagnostics.info(.macho, "Embedding", [
            "template \(template.lastPathComponent), \(templateBytes.count) byte(s)",
            "reserved \(reserved.size) byte(s) at file \(reserved.offset)",
            "needed \(payload.count) byte(s), \(writable.count) after trimming trailing zeros",
            "manifest \(embedded.manifest.modules.count) module(s) in \(ModuleManifest.manifestRegion) byte(s)",
            "index version \(embedded.version), \(embedded.gateCount) gate record(s)",
            "sections \(plan.sectionList.joined(separator: ", "))"
        ])

        guard EmbedPlanner.payloadFitsReservation(
            payloadBytes: UInt64(payload.count),
            reservationBytes: reserved.size
        ) else {
            let needed = ByteText.string(Int64(payload.count))
            let available = ByteText.string(Int64(reserved.size))
            let message = "The rewritten modules need \(needed) in __TEXT,__dmcode, but the template reserves "
                + "\(available). The game payload was not embedded; this build has stopped before packaging, "
                + "so no IPA was produced. Rebuild the host with a larger compile-time reservation."
            Diagnostics.error(.macho, "The game payload exceeds the executable reservation", [
                "needed \(payload.count) byte(s)",
                "reserved \(reserved.size) byte(s)"
            ])
            report(LogLine(level: .bad, text: "  " + message))
            return .failed(message)
        }

        do {
            try manager.createDirectory(at: output, withIntermediateDirectories: true)
        } catch {
            return .failed("The linked folder could not be created: \(error.localizedDescription)")
        }

        var written: (bytes: [UInt8], written: MachOWriter.Written, image: MachO.Image)
        do {
            written = try MachOWriter.write(
                writable,
                toSectionIn: "__TEXT",
                section: "__dmcode",
                of: templateBytes,
                fileLength: UInt64(templateBytes.count)
            )
        } catch {
            // The writer refusing is the stage's own contract failing, so this one stays
            // `.failed`: it means the reservation and the payload disagree in a way `guard`
            // above did not catch, which is a fault in this project rather than in the game.
            Diagnostics.error(.macho, "The writer refused the embed", error)
            return .failed("The writer refused to place the game's code: \(error.localizedDescription)")
        }

        if embedded.version == 3, let gateSection {
            guard UInt64(embedded.gates.count) <= gateSection.size else {
                return .failed(
                    "The gate table needs \(embedded.gates.count) byte(s) and __TEXT,__dmmeta reserves "
                        + "\(gateSection.size). Nothing was written."
                )
            }
            do {
                written = try MachOWriter.write(
                    embedded.gates,
                    toSectionIn: "__TEXT",
                    section: "__dmmeta",
                    of: written.bytes,
                    fileLength: UInt64(written.bytes.count)
                )
            } catch {
                Diagnostics.error(.macho, "The writer refused the gate table", error)
                return .failed("The writer refused to place the gate table: \(error.localizedDescription)")
            }
        }

        let linked = output.appendingPathComponent(template.lastPathComponent)
        do {
            try Data(written.bytes).write(to: linked, options: .atomic)
            try manager.setAttributes(
                [.posixPermissions: NSNumber(value: Int16(0o755))],
                ofItemAtPath: linked.path
            )
        } catch {
            return .failed("The linked executable could not be written: \(error.localizedDescription)")
        }

        let executableSegments = written.image.segments.filter { $0.initialProtection & 0x4 != 0 }
        Diagnostics.info(.macho, "Linked executable written", [
            "path \(linked.path)",
            "bytes \(written.bytes.count)",
            "placed \(written.written.bytesWritten) byte(s) at file \(written.written.fileOffset)",
            "address 0x\(String(written.written.address, radix: 16))",
            "capacity \(written.written.capacity)",
            "segments \(written.image.segments.count)",
            "executable segments \(executableSegments.map { $0.name }.joined(separator: ", "))",
            "signature removed \(written.written.removedCodeSignature)"
        ])

        if executableSegments.count != 1 {
            // The file is removed, not left for the package stage: `packageStage` packages a
            // linked executable whenever one is on disk, so leaving this here would ship an
            // executable this stage has just said is wrong.
            try? manager.removeItem(at: linked)
            return .failed(
                "The linked executable has \(executableSegments.count) segments with execute permission. Apple "
                    + "allows one, and this stage is supposed to add none. Nothing was packaged from it."
            )
        }

        let identities = plan.modules.map { "\($0.name)=\($0.buildID)" }.joined(separator: ", ")
        let indexText = embedded.version == 3
            ? "The signed index is v3: \(embedded.manifest.modules.count) module record(s) and "
                + "\(embedded.gateCount) gate record(s), the gates in __TEXT,__dmmeta. Play in the built app "
                + "accepts v3 and hands these modules to the vendored loader, which maps each packed piece and "
                + "registers its gates. "
            : "An index of \(embedded.manifest.modules.count) module(s) sits in the first "
                + "\(ModuleManifest.manifestRegion) bytes of the section, in the legacy layout Play refuses. "
        return .done(
            "The game's code is in the executable: \(writable.count) byte(s) written into __TEXT,__dmcode at file "
                + "offset \(written.written.fileOffset), and the executable still has "
                + "\(written.image.segments.count) segment(s) with exactly one able to execute "
                + "(\(executableSegments.map { $0.name }.joined(separator: ", "))). Modules: \(identities). "
                + indexText
                + "The stale signature was removed, so the sideloader signs this. "
                + "**Not proven on a device**: no indexed build has been installed and run, so whether iOS maps "
                + "these pages, and whether the game reaches its first frame, is still open."
        )
    }

    private static func packageStage(context: Context, report: Reporter) async -> StageOutcome {
        let buildFolder = context.layout.builds
            .appendingPathComponent(context.jobID.uuidString, isDirectory: true)
        let linked = buildFolder.appendingPathComponent("linked", isDirectory: true)
        let output = buildFolder.appendingPathComponent("ipa", isDirectory: true)

        let manager = FileManager.default
        // **The packaged binary has to be `MH_EXECUTE`.** iOS launches an app by running the file
        // its `Info.plist` names, so an IPA carrying an `MH_DYLIB` installs and then does nothing
        // — which is worse than no IPA, because it looks like a finished build. That is what a
        // dylib-converting install offers: its own main binary. Stage 9 has already said the
        // game's code is not in this build; this says the archive would not launch either.
        //
        // **The fallback is the app's own executable, never another file in the bundle.** When
        // there is no linked output this stage packages the app itself, and the only file that
        // means is the one the bundle names. A `MH_EXECUTE` the search found elsewhere could be a
        // framework's or a helper's, and packaging that as the app's main binary would make an
        // archive that is worse than the app it came from.
        let template = Bundle.main.executableURL
        guard let template else {
            return .skipped(
                "The app's own executable could not be located, so there is no name to package under and "
                    + "no binary to put in the archive. Nothing was packaged."
            )
        }
        let namedType = MachO.fileType(ofFileAt: template)
        // A relabelled copy of the app is offered back as the program it is, under the same three
        // conditions `rejectedTemplate` uses, so this stage and stage 9 agree on what the file is.
        let recovered: [UInt8]?
        if namedType == MachO.fileTypeExecute {
            recovered = nil
        } else {
            let choice = locateTemplate()
            if case .recovered(_, let bytes, _) = choice {
                recovered = bytes
            } else {
                Diagnostics.warn(.io, "There is no launchable executable to package")
                return .skipped(noTemplateNote(choice))
            }
        }
        let executable = linked.appendingPathComponent(template.lastPathComponent)
        // The link stage can still produce nothing when it has no rewritten module or skips an
        // unusable template. A package stage that refused in that case would mean the pipeline
        // never produces an IPA at all, so it packages the app's own executable instead and says
        // the game's code is not in it. Reservation overflow is a hard link failure and never
        // reaches this fallback.
        let carriesGameCode = manager.fileExists(atPath: executable.path)
        let packagedExecutable: URL
        if carriesGameCode {
            packagedExecutable = executable
        } else if let recovered {
            // A recovered template has to reach the archive as a file, and the file on disk is
            // the relabelled one. Writing the corrected bytes beside the output rather than
            // over the app's own executable: the running app is the app, and rewriting its
            // main binary underneath it would be a change to the installation.
            let corrected = output.appendingPathComponent(template.lastPathComponent)
            do {
                try manager.createDirectory(at: output, withIntermediateDirectories: true)
                try Data(recovered).write(to: corrected, options: .atomic)
                try manager.setAttributes(
                    [.posixPermissions: NSNumber(value: Int16(0o755))],
                    ofItemAtPath: corrected.path
                )
            } catch {
                return .failed("The corrected executable could not be written: \(error.localizedDescription)")
            }
            Diagnostics.warn(.io, "Packaging the app's executable with its header corrected", [
                "\(template.lastPathComponent) is \(MachO.fileTypeName(MachO.fileTypeDylib)) in this install",
                "packaged from \(corrected.path), read as MH_EXECUTE with no other byte changed"
            ])
            packagedExecutable = corrected
        } else {
            packagedExecutable = template
        }
        if !carriesGameCode {
            Diagnostics.warn(.io, "Packaging without the game's code", [
                "no linked executable at \(executable.path)",
                "using the app's own executable \(template.lastPathComponent)"
            ])
            report(LogLine(
                level: .warn,
                text: "  No linked executable was produced, so the app is packaged without the game's code."
            ))
        }
        guard let infoPlist = Bundle.main.url(forResource: "Info.plist", withExtension: nil) else {
            return .failed("The app's Info.plist could not be located, so the packaged app would have none.")
        }

        let game = context.resolvedGame
        let appName = game.name.isEmpty ? "SwitchForge" : game.name
        var placements: [HostBundle.Placement] = bundleResources(
            except: [template.lastPathComponent, appName]
        )
        let image = buildFolder
            .appendingPathComponent("data", isDirectory: true)
            .appendingPathComponent("GameData", isDirectory: true)
            .appendingPathComponent(GameDataArchive.imageName)

        let plist: URL
        do {
            try manager.createDirectory(at: output, withIntermediateDirectories: true)
            plist = try renamedInfoPlist(
                from: infoPlist,
                to: output,
                appName: appName,
                titleID: game.titleID
            )
        } catch {
            return .failed("The app's property list could not be prepared: \(error.localizedDescription)")
        }

        var identityWritten: String?
        if manager.fileExists(atPath: image.path) {
            do {
                let value = try RomFSIdentity.write(
                    image: image,
                    to: output,
                    title: game.titleID,
                    version: game.version,
                    build: game.buildID
                )
                placements.append(HostBundle.Placement(
                    source: output.appendingPathComponent(RomFSIdentity.hostIdentityName),
                    path: RomFSIdentity.hostIdentityName
                ))
                identityWritten = value.text
            } catch {
                Diagnostics.warn(.io, "The image identity could not be written", [error.localizedDescription])
            }
        }

        // Write the installed-game manifest so the runtime can identify and validate
        // this build's embedded payload on the next launch. Without it, the Library
        // cannot associate the embedded code with an imported game and Play cannot
        // proceed.
        if carriesGameCode {
            do {
                let linkedData = try Data(contentsOf: executable)
                let linkedImage = try MachO.parse([UInt8](linkedData), fileLength: UInt64(linkedData.count))

                var codeSHA256 = ""
                var gateSHA256 = ""
                var modules: [InstalledGameManifest.Module] = []
                var gateCount: UInt32 = 0

                if let codeSection = linkedImage.section("__TEXT", "__dmcode") {
                    let start = Int(codeSection.offset)
                    let end = Int(codeSection.fileEnd)
                    let codeData = linkedData.subdata(in: start..<end)
                    codeSHA256 = SHA256.hash(data: codeData)
                        .map { String(format: "%02x", $0) }.joined()

                    let snapshot = try InstalledGameManifest.embeddedModules(in: codeData)
                    modules = snapshot.modules
                    gateCount = snapshot.gateCount
                }

                if let gateSection = linkedImage.section("__TEXT", "__dmmeta") {
                    let start = Int(gateSection.offset)
                    let end = Int(gateSection.fileEnd)
                    let gateData = linkedData.subdata(in: start..<end)
                    gateSHA256 = SHA256.hash(data: gateData)
                        .map { String(format: "%02x", $0) }.joined()
                }

                let romFSIdentity: String
                if manager.fileExists(atPath: image.path) {
                    let value = try RomFSIdentity.value(
                        ofImageAt: image,
                        title: game.titleID,
                        version: game.version,
                        build: game.buildID
                    )
                    romFSIdentity = value.text
                } else {
                    romFSIdentity = ""
                }

                let manifest = InstalledGameManifest(
                    game: game,
                    modules: modules,
                    gateCount: gateCount,
                    codeSHA256: codeSHA256,
                    gateSHA256: gateSHA256,
                    romFSIdentity: romFSIdentity
                )
                try manifest.validate()
                let manifestURL = output.appendingPathComponent(InstalledGameManifest.fileName)
                try manifest.write(to: output)
                placements.append(HostBundle.Placement(
                    source: manifestURL,
                    path: InstalledGameManifest.fileName
                ))
                Diagnostics.info(.io, "Installed game manifest written", [
                    "modules \(modules.count)",
                    "gates \(gateCount)",
                    "code SHA-256 \(codeSHA256)",
                    "gate SHA-256 \(gateSHA256)"
                ])
            } catch {
                Diagnostics.error(.io, "The installed game manifest could not be written",
                                  [error.localizedDescription])
                return .failed("The installed game manifest could not be written: \(error.localizedDescription)")
            }
        }

        let app = IPAPackager.App(
            appName: appName,
            executable: packagedExecutable,
            infoPlist: plist,
            placements: placements,
            gameDataImage: manager.fileExists(atPath: image.path) ? image : nil
        )
        let ipa = output.appendingPathComponent("\(appName)\(IPAPackager.suffix)")

        do {
            try manager.createDirectory(at: output, withIntermediateDirectories: true)
            let result = try IPAPackager.write(app, to: ipa)
            Diagnostics.info(.io, "IPA written", [
                "path \(result.path)",
                "app \(result.appPath)",
                "entries \(result.entryCount), files \(result.fileCount)",
                "bytes \(result.uncompressedBytes), compressed \(result.compressedBytes)"
            ])
            for step in result.steps {
                Diagnostics.info(.io, "\(step.title): \(step.detail)")
                report(LogLine(level: .good, text: "\(step.title): \(step.detail)"))
            }
            var published: String?
            if manager.fileExists(atPath: image.path),
               let documents = manager.urls(for: .documentDirectory, in: .userDomainMask).first {
                do {
                    published = try RomFSIdentity.publish(image: image, in: documents).lastPathComponent
                    Diagnostics.info(.io, "Game data linked for the runtime", [image.path])
                } catch {
                    Diagnostics.warn(.io, "The game data could not be linked for the runtime",
                                     [error.localizedDescription])
                }
            }
            return .done(
                "Packaged \(result.appPath) as \(ipa.lastPathComponent): \(result.fileCount) file(s), "
                    + "\(ByteText.string(result.uncompressedBytes)) uncompressed, "
                    + "\(ByteText.string(result.compressedBytes)) in the archive. Every entry was read back out of "
                    + "it. "
                    + (identityWritten.map { "The image identity is \($0). " } ?? "There was no game-data image, so no romfs.id was written. ")
                    + (published.map { "The image is linked at Documents/\($0), where the runtime's Play screen looks for it. " } ?? "")
                    + (carriesGameCode
                        ? "The app carries the game's rewritten code. "
                        : "**The app does not carry the game's code**, because the link stage could not place it. ")
                    + "The bundle is unsigned: the sideloader signs it. The game's data is deliberately not in it. "
                    + (carriesGameCode
                        ? "Embedding and packaging do not prove device runtime execution, shader translation or gameplay."
                        : "This fallback IPA reuses the app's own executable and has no installed game manifest for this build. "
                            + (recovered == nil
                                ? ""
                                : "Its executable's header was corrected to MH_EXECUTE without changing other bytes. ")
                            + "Packaging it does not establish a runnable game.")
            )
        } catch {
            Diagnostics.error(.io, "Packaging failed", error)
            return .failed(error.localizedDescription)
        }
    }

    /// Every file in the running app's bundle, so the packaged app is the whole app rather
    /// than just its binary.
    ///
    /// **Why this exists.** The package stage builds `Payload/<Game>.app` from a list, and
    /// that list used to hold three files: the executable, `Info.plist` and `romfs.id`. A
    /// 36 MB app became a 3-file archive with no `Assets.car`, no localisations and no
    /// embedded frameworks — smaller than the app it was made from, and not the app.
    ///
    /// Everything is carried except the four things that must not be: the binary, which is
    /// replaced by the linked one; the property list, which is rewritten for the game; the
    /// signature, which the sideloader makes again; and the game's own data, which stays
    /// outside the app.
    private static func bundleResources(except reserved: Set<String>) -> [HostBundle.Placement] {
        let manager = FileManager.default
        let root = Bundle.main.bundleURL
        let prefix = root.path + "/"
        let skippedFolders: Set<String> = ["_CodeSignature", "SC_Info", "__MACOSX"]
        let skippedNames: Set<String> = [
            "embedded.mobileprovision",
            ".DS_Store",
            "PkgInfo",
            "LCAppInfo.plist",
            "LCAppIconDark.png",
            "LCAppExtension.plist",
            RomFSIdentity.hostIdentityName,
            InstalledGameManifest.fileName
        ]
        var placements: [HostBundle.Placement] = []
        guard let walker = manager.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return placements }

        for case let url as URL in walker {
            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            if isDirectory {
                if skippedFolders.contains(url.lastPathComponent) { walker.skipDescendants() }
                continue
            }
            guard url.path.hasPrefix(prefix) else { continue }
            let path = String(url.path.dropFirst(prefix.count))
            let name = url.lastPathComponent
            guard !skippedNames.contains(name), !reserved.contains(path) else { continue }
            guard path != IPAPackager.infoPlistName else { continue }
            guard !IPAPackager.gameDataNames.contains(name.lowercased()) else { continue }
            placements.append(HostBundle.Placement(source: url, path: path))
        }
        return placements
    }

    private static func renamedInfoPlist(
        from source: URL,
        to folder: URL,
        appName: String,
        titleID: String
    ) throws -> URL {
        let data = try Data(contentsOf: source)
        guard var plist = try PropertyListSerialization.propertyList(
            from: data, options: [], format: nil
        ) as? [String: Any] else {
            throw BuildPipeline.Failure.notAPropertyList(source.lastPathComponent)
        }
        plist["CFBundleExecutable"] = appName
        plist["CFBundleName"] = appName
        plist["CFBundleDisplayName"] = appName
        if !titleID.isEmpty {
            plist["CFBundleIdentifier"] = "com.shplash.switchforge.game.\(titleID.lowercased())"
        }
        let written = try PropertyListSerialization.data(
            fromPropertyList: plist, format: .xml, options: 0
        )
        let destination = folder.appendingPathComponent(IPAPackager.infoPlistName)
        try written.write(to: destination, options: .atomic)
        return destination
    }

    enum Failure: LocalizedError {
        case notAPropertyList(String)

        var errorDescription: String? {
            switch self {
            case .notAPropertyList(let name):
                return "\(name) is not a property list this app can read, so the packaged bundle would have no "
                    + "executable name in it."
            }
        }
    }

    private static func dataStage(context: Context, report: Reporter) async -> StageOutcome {
        // The archive is written from a published RomFS extraction, so it depends on
        // the `romfs` stage having run in this job and published its manifest.
        let extractFolder = context.layout.builds
            .appendingPathComponent(context.jobID.uuidString, isDirectory: true)
            .appendingPathComponent("extract", isDirectory: true)
        let romfs = extractFolder.appendingPathComponent("RomFS", isDirectory: true)

        let extraction: RomFSExtractor.Manifest
        do {
            extraction = try RomFSExtractor.loadManifest(at: romfs)
        } catch {
            Diagnostics.error(.archive, "No verified RomFS extraction to image", error, [romfs.path])
            return .blocked(
                "There is no verified RomFS extraction to archive. Run the game-data stage first: "
                    + "the archive is written from its manifest, so a half-extracted folder cannot become "
                    + "an archive. \(error.localizedDescription)"
            )
        }
        Diagnostics.info(.archive, "Imaging from the extraction manifest", [
            "files \(extraction.files.count)",
            "bytes \(extraction.totalBytes)",
            "identity \(extraction.identity)",
            "section \(extraction.sectionIndex) at \(extraction.sectionOffset) length \(extraction.sectionLength)",
            "cipher \(extraction.cipher)"
        ])

        // The archive is the same bytes as the extraction, so it needs that much free
        // space beside it, plus the index.
        let needed = Int64(extraction.totalBytes) + 64 * 1_000_000
        let available = DeviceStorage.available(at: context.layout.root)
        Diagnostics.info(.io, "Image space: \(available) available, \(needed) wanted")
        if available < needed {
            Diagnostics.error(.io, "Not enough free space to write the image")
            return .blocked(
                "The archive needs about \(ByteText.string(needed)) free beside the extracted game data "
                    + "and the device has \(ByteText.string(available)). Free space and try again."
            )
        }

        let output = context.layout.builds
            .appendingPathComponent(context.jobID.uuidString, isDirectory: true)
            .appendingPathComponent("data", isDirectory: true)
            .appendingPathComponent("GameData", isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: output.deletingLastPathComponent(), withIntermediateDirectories: true
            )
        } catch {
            return .failed("The archive folder could not be created: \(error.localizedDescription)")
        }

        do {
            // Off the main actor: this copies the game's data, which is gigabytes.
            //
            // **The token goes with it.** `GameDataArchive.write` takes an
            // `isCancelled` closure that defaults to `{ false }`, and this call used to
            // omit it — so the image stage was the one expensive stage a stop could not
            // reach. The copy would run to completion while the screen said the build
            // had stopped, writing a multi-gigabyte image nobody was waiting for.
            let token = context.cancellation
            let result = try await Task.detached(priority: .userInitiated) {
                try GameDataArchive.write(
                    romFS: romfs,
                    extraction: extraction,
                    output: output,
                    isCancelled: { token.isCancelled }
                )
            }.value
            for step in result.steps {
                Diagnostics.info(.archive, "\(step.title): \(step.detail)")
                report(LogLine(level: .good, text: "\(step.title): \(step.detail)"))
            }
            Diagnostics.info(.archive, "Image finished", [
                "files \(result.fileCount), entries \(result.entryCount)",
                "bytes \(result.totalBytes), image \(result.imageBytes), index \(result.indexBytes)",
                "verified \(result.verifiedBytes)",
                "identity \(result.identity)",
                "path \(result.imagePath)",
                "manifest \(result.manifestPath)",
                "reused \(result.alreadyComplete)"
            ])
            if result.alreadyComplete {
                return .done(
                    "The game data image was already written and verified: \(result.fileCount) file(s), "
                        + "\(ByteText.string(result.totalBytes)), every one re-checked against it. Nothing was "
                        + "rewritten. It is at \(result.imagePath)."
                )
            }
            return .done(
                "Game data imaged: \(result.fileCount) file(s), \(ByteText.string(result.totalBytes)), as one "
                    + "\(ByteText.string(result.imageBytes)) file with a "
                    + "\(ByteText.string(result.indexBytes)) index over \(result.entryCount) entries. Every file "
                    + "was read back out of the image and its SHA-256 matched before it was published. Its "
                    + "identity is \(result.identity); it is at \(result.imagePath)."
            )
        } catch let error as GameDataArchive.Error {
            Diagnostics.error(.archive, "Writing the image failed", error)
            if case .cancelled = error {
                // A stop is reported as a stop, in its own words. The staging folder is
                // removed by the writer, so nothing half-written can be mistaken for an
                // image and no incomplete image is published.
                return .failed(error.localizedDescription)
            }
            return .failed(error.localizedDescription)
        } catch {
            Diagnostics.error(.archive, "Writing the image failed", error)
            return .failed("Imaging failed: \(error.localizedDescription)")
        }
    }
}
