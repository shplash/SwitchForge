import Foundation
import SwiftUI

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var games: [GameRecord] = []
    @Published private(set) var builds: [BuildJob] = []
    @Published private(set) var keySummary: KeyFileSummary?
    @Published private(set) var installedGame: InstalledGameManifest?
    @Published private(set) var installedGameLoadCompleted = false
    @Published var activeBuildID: UUID?
    @Published var lastError: String?

    private(set) var layout = StorageLayout(
        root: URL.documentsDirectory.appendingPathComponent("SwitchForge", isDirectory: true)
    )

    /// The job currently being written to. Held separately from `builds` so a
    /// stage update is one array write rather than a lookup per log line.
    private var runningTask: Task<Void, Never>?
    /// The build's cancellation signal, and which build owns it.
    ///
    /// `runningTask` alone is not enough: `Task.cancel()` on it does not reach the
    /// `Task.detached` work a stage dispatches, so the token is what the extraction
    /// actually asks. `activeJobID` exists so a finishing build only clears its **own**
    /// reference — without it, a build that outlives a newer one would clear the newer
    /// build's task and leave the app thinking it was idle while that build still ran.
    private var activeToken: CancellationToken?
    private var activeJobID: UUID?

    // MARK: - Lifecycle

    func load() async {
        do {
            try layout.create()
        } catch {
            lastError = "The app's storage could not be created: \(error.localizedDescription)"
            return
        }
        games = decode([GameRecord].self, at: layout.recordsURL) ?? []
        builds = decode([BuildJob].self, at: layout.buildsURL) ?? []

        // A build that was running when the app was suspended or killed is not
        // running now. Saying so is better than showing a frozen progress bar.
        for index in builds.indices where builds[index].status == .running {
            builds[index].status = .failed
            builds[index].blocker = "The app stopped while this build was running. iOS suspends apps in the background, so a build has to be restarted."
            builds[index].finishedAt = Date()
            // The streaming log stops at the moment the process died, which is the
            // most useful thing in it. Say why it ends there rather than leaving a
            // reader to wonder whether the run finished.
            noteInterruptedBuild(builds[index])
        }
        saveBuilds()
        installedGame = nil
        do {
            installedGame = try InstalledGameManifest.load(from: Bundle.main.bundleURL)
            if let manifest = installedGame,
               !games.contains(where: { $0.id == manifest.gameID }) {
                games.insert(manifest.gameRecord, at: 0)
                saveGames()
            }
        } catch {
            lastError = error.localizedDescription
        }
        installedGameLoadCompleted = true
        keySummary = decode(KeyFileSummary.self, at: layout.keys.appendingPathComponent("keys.json"))
    }

    /// Appends the reason a log ends mid-build, without disturbing what it recorded.
    private func noteInterruptedBuild(_ build: BuildJob) {
        let url = diagnosticsURL(for: build.id)
        let note = "\n\(Date().ISO8601Format()) ERROR   system   "
            + "the app was stopped while this build was running, so the log ends here; "
            + "the build did not finish and its output is incomplete\n"
        if let handle = try? FileHandle(forWritingTo: url) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(note.utf8))
            try? handle.close()
        }
    }

    // MARK: - Import

    func importGame(from urls: [URL]) async {
        guard !urls.isEmpty else { return }

        var record = GameRecord(
            titleID: "",
            name: suggestedName(for: urls),
            version: "",
            buildID: "",
            files: [],
            notes: []
        )
        let folder = layout.folder(for: record)

        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for url in urls {
                try copyIntoGameFolder(url: url, destination: folder)
            }
        } catch {
            lastError = "Importing failed: \(error.localizedDescription)"
            try? FileManager.default.removeItem(at: folder)
            return
        }

        let files = PackageInspector.scan(folder: folder)
        record.files = files

        if files.isEmpty {
            record.notes.append("The import produced no files.")
        }
        if files.allSatisfy({ $0.kind == .unknown }) {
            record.notes.append("No file in this import was recognised as a Switch package. Check that you picked the game's own .nsp, .xci, .nsz or .xcz files.")
        }
        if files.contains(where: { $0.kind == .nup }) {
            record.notes.append("This is a Switch 2 container (NUP). nxnative builds those for the Mac only, so a phone build is further away than for a Switch 1 game.")
        }

        games.append(record)
        saveGames()
    }

    private func suggestedName(for urls: [URL]) -> String {
        // A folder import is named after the folder; a file import after the
        // file, with the common `[title id]` and `[vN]` tags stripped so the
        // library reads like a game rather than a dump.
        let first = urls[0]
        var name: String
        if (try? first.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
            name = first.lastPathComponent
        } else {
            name = first.deletingPathExtension().lastPathComponent
        }
        name = name.replacingOccurrences(of: #"\s*\[[0-9A-Fa-f]{16}\]"#, with: "", options: .regularExpression)
        name = name.replacingOccurrences(of: #"\s*\[v\d+\]"#, with: "", options: .regularExpression)
        name = name.replacingOccurrences(of: #"\s*\[(UPD|DLC|BASE)\]"#, with: "", options: [.regularExpression, .caseInsensitive])
        name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "Untitled game" : name
    }

    private func copyIntoGameFolder(url: URL, destination: URL) throws {
        let manager = FileManager.default
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
        if isDirectory {
            // Flatten one level: a picked folder's own files land directly in
            // the game folder, so the scan and every later stage see one tree.
            let children = try manager.contentsOfDirectory(
                at: url, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]
            )
            for child in children {
                guard (try? child.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
                let target = uniqueURL(for: child.lastPathComponent, in: destination)
                try manager.copyItem(at: child, to: target)
            }
        } else {
            let target = uniqueURL(for: url.lastPathComponent, in: destination)
            try manager.copyItem(at: url, to: target)
        }
    }

    private func uniqueURL(for name: String, in folder: URL) -> URL {
        let manager = FileManager.default
        var candidate = folder.appendingPathComponent(name)
        var counter = 2
        while manager.fileExists(atPath: candidate.path) {
            let base = (name as NSString).deletingPathExtension
            let ext = (name as NSString).pathExtension
            let suffixed = ext.isEmpty ? "\(base) \(counter)" : "\(base) \(counter).\(ext)"
            candidate = folder.appendingPathComponent(suffixed)
            counter += 1
        }
        return candidate
    }

    func renameGame(_ game: GameRecord, to name: String) {
        guard let index = games.firstIndex(where: { $0.id == game.id }) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        games[index].name = trimmed
        saveGames()
    }

    func deleteGame(_ game: GameRecord) {
        try? FileManager.default.removeItem(at: layout.folder(for: game))
        games.removeAll { $0.id == game.id }
        saveGames()
    }

    // MARK: - Keys

    func importKeys(from url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        do {
            let summary = try KeyFileInspector.inspect(url: url)
            try layout.create()
            // Only the summary is persisted. The key file itself is copied so a
            // later extraction stage can read it, and it stays in the app's own
            // container, excluded from any export.
            let destination = layout.keys.appendingPathComponent("prod.keys")
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.copyItem(at: url, to: destination)
            try encode(summary, to: layout.keys.appendingPathComponent("keys.json"))

            var stored = summary
            stored.notes.append("The file is kept at Keys/prod.keys inside this app and is never uploaded or exported.")
            keySummary = stored
        } catch {
            lastError = error.localizedDescription
        }
    }

    func removeKeys() {
        try? FileManager.default.removeItem(at: layout.keys.appendingPathComponent("prod.keys"))
        try? FileManager.default.removeItem(at: layout.keys.appendingPathComponent("keys.json"))
        keySummary = nil
    }

    var hasKeyFile: Bool {
        FileManager.default.fileExists(atPath: layout.keys.appendingPathComponent("prod.keys").path)
    }

    // MARK: - Builds

    /// Where a build's detailed log is written.
    ///
    /// It lives beside the build's own output rather than in one shared file, so a
    /// build that is deleted takes its log with it and two builds cannot interleave.
    func diagnosticsURL(for jobID: UUID) -> URL {
        layout.builds
            .appendingPathComponent(jobID.uuidString, isDirectory: true)
            .appendingPathComponent("diagnostics.log")
    }

    /// The `.ipa` a build published, so the app can offer it without the user finding it.
    private func publishedIPA(for jobID: UUID) -> String? {
        let folder = layout.builds
            .appendingPathComponent(jobID.uuidString, isDirectory: true)
            .appendingPathComponent("ipa", isDirectory: true)
        let manager = FileManager.default
        let names = (try? manager.contentsOfDirectory(atPath: folder.path)) ?? []
        return names
            .filter { $0.hasSuffix(IPAPackager.suffix) }
            .map { folder.appendingPathComponent($0) }
            .max { left, right in
                let leftAt = (try? left.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? .distantPast
                let rightAt = (try? right.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? .distantPast
                return leftAt < rightAt
            }?
            .path
    }

    /// The full report for a build, header and all, built from the live recorder if
    /// the build is still running or from the file it left if it is finished.
    func diagnosticsText(for build: BuildJob) -> String {
        var header = Diagnostics.environment()
        header.insert("Game: \(build.gameName) (\(build.titleID.isEmpty ? "no title ID" : build.titleID))", at: 0)
        header.append("Status: \(build.status.label)")
        if let blocker = build.blocker { header.append("Stopped: \(blocker)") }

        var footer = ["Stages:"]
        for stage in build.stages {
            footer.append("  [\(stage.state.rawValue)] \(stage.title)"
                + (stage.note.map { " — \($0)" } ?? ""))
        }

        // A finished build's recorder is closed, so the file is the record. A running
        // one is still in memory, and its file is only partly flushed.
        if let recorder = Diagnostics.recorder, build.status == .running {
            return Diagnostics.report(title: build.gameName, header: header, footer: footer)
                + "\n\n(live: \(recorder.snapshot().count) events so far)"
        }
        let url = diagnosticsURL(for: build.id)
        if let text = try? String(contentsOf: url, encoding: .utf8) {
            return text + "\n\n--- summary ---\n" + footer.joined(separator: "\n")
        }
        if let recorder = Diagnostics.recorder {
            return Diagnostics.report(title: build.gameName, header: header, footer: footer)
        }
        return ["SwitchForge diagnostics", "", "No detailed log was recorded for this build.",
                "", "--- summary ---"] .joined(separator: "\n")
            + "\n" + footer.joined(separator: "\n")
    }

    func startBuild(for game: GameRecord, kind: PipelineKind) {
        guard runningTask == nil else { return }

        var job = BuildJob(
            gameID: game.id,
            gameName: game.name,
            titleID: game.titleID,
            stages: StageCatalog.stages(for: kind)
        )
        job.log.append(LogLine(text: "Build started for \(game.name)."))
        builds.insert(job, at: 0)
        activeBuildID = job.id
        let jobID = job.id

        // The detailed log starts before anything else does, so a failure in the very
        // first stage is recorded rather than being the one thing missing.
        Diagnostics.begin(url: diagnosticsURL(for: jobID))
        for line in Diagnostics.environment() { Diagnostics.info(.system, line) }
        Diagnostics.info(.pipeline, "Build started: \(game.name)")
        Diagnostics.debug(.pipeline, "Pipeline \(kind.rawValue), \(job.stages.count) stage(s)", [
            "game id \(game.id.uuidString)",
            "files \(game.files.count)",
            "title id \(game.titleID.isEmpty ? "(none)" : game.titleID)",
            "notes \(game.notes.isEmpty ? "(none)" : game.notes.joined(separator: " | "))",
            "root \(layout.root.path)"
        ])
        Diagnostics.debug(.io, "Storage", [
            "games \(layout.games.path)",
            "builds \(layout.builds.path)",
            "keys \(layout.keys.path)",
            "cache \(layout.cache.path)"
        ])

        let token = CancellationToken()
        activeToken = token
        activeJobID = jobID
        runningTask = Task { [weak self] in
            guard let self else { return }
            await self.execute(jobID: jobID, game: game, kind: kind, cancellation: token)
            // Only this build may clear the reference. A build that finished after a
            // newer one started must not make the app think the newer one is over.
            await MainActor.run { [weak self] in
                guard let self, self.activeJobID == jobID else { return }
                self.runningTask = nil
                self.activeToken = nil
                self.activeJobID = nil
            }
        }
    }

    private func execute(
        jobID: UUID,
        game: GameRecord,
        kind: PipelineKind,
        cancellation: CancellationToken
    ) async {
        let context = BuildPipeline.Context(
            layout: layout,
            game: game,
            keySummary: keySummary,
            kind: kind,
            jobID: jobID,
            cancellation: cancellation,
            // The title ID and the module's build ID are only knowable by decrypting the
            // game's own bytes, so they are recorded when a stage reads them — not at
            // import, and never from the `[0100…]` tag in a file name or from the
            // `[v0]` in it, which are text somebody typed.
            onGameFacts: { [weak self] facts in
                Task { @MainActor [weak self] in
                    self?.record(facts, forGameID: game.id)
                }
            }
        )

        let stages = builds.first { $0.id == jobID }?.stages ?? []
        var began = Date()

        // The loop itself lives in `PipelineRunner`, so the order, the rule that a
        // stopped stage stops the rest and the cancellation checkpoints can be tested
        // without a device, a package or a running build. What stays here is everything
        // that touches the app's own state.
        let run = await PipelineRunner.run(
            stages: stages,
            isCancelled: { Task.isCancelled || cancellation.isCancelled },
            onStart: { index, stage in
                began = Date()
                self.setStageState(jobID: jobID, index: index, state: .running)
                self.appendLog(jobID: jobID, LogLine(text: "\(stage.title): \(stage.detail)"))
                Diagnostics.info(.pipeline, "── stage \(index + 1)/\(stages.count): \(stage.title)")
                Diagnostics.debug(.pipeline, "Stage detail", [stage.detail])
            },
            onSkip: { index, _ in
                self.setStageState(jobID: jobID, index: index, state: .skipped)
                Diagnostics.warn(.pipeline, "Stage \(index + 1) of \(stages.count) skipped after a stop")
            },
            onOutcome: { index, stage, outcome in
                self.record(outcome, jobID: jobID, index: index, stage: stage, began: began)
            },
            stopsTheRun: { outcome in
                switch outcome {
                case .done, .skipped: return false
                case .blocked, .failed: return true
                }
            },
            body: { stage in
                await BuildPipeline.runForConverter(stage: stage, context: context) { line in
                    Task { @MainActor [weak self] in self?.appendLog(jobID: jobID, line) }
                }
            }
        )

        // The stage that stopped the run is the one whose note becomes the blocker.
        // It is read back from the run rather than kept in a variable of its own, so
        // there is one record of what happened instead of two that can disagree.
        let blocker = run.stoppedAt.flatMap { index -> String? in
            guard stages.indices.contains(index), let outcome = run.outcomes[index] else { return nil }
            return blockerLine(for: stages[index], outcome: outcome)
        }

        // A build is cancelled when the user stopped it, whatever the stages then
        // reported: an extractor that throws on its stop arrives here as a failed
        // outcome, and showing that as a failure would blame the game for the user's
        // own click. Both signals are checked because `Task.isCancelled` covers the app
        // tearing the task down, which never touches the token.
        finish(
            jobID: jobID,
            blocker: blocker,
            cancelled: cancellation.isCancelled || Task.isCancelled
        )
    }

    /// One stage's outcome, written where the screen and the log can see it.
    private func record(
        _ outcome: BuildPipeline.StageOutcome,
        jobID: UUID,
        index: Int,
        stage: BuildStage,
        began: Date
    ) {
        let took = String(format: "%.1f", Date().timeIntervalSince(began) * 1000)

        switch outcome {
        case .done(let note):
            setStage(jobID: jobID, index: index, state: .done, note: note)
            appendLog(jobID: jobID, LogLine(level: .good, text: "\(stage.title): \(note)"))
            Diagnostics.info(.pipeline, "stage done in \(took) ms: \(stage.title)", [note])
        case .skipped(let note):
            setStage(jobID: jobID, index: index, state: .skipped, note: note)
            appendLog(jobID: jobID, LogLine(level: .warn, text: "\(stage.title): \(note)"))
            Diagnostics.warn(.pipeline, "stage skipped in \(took) ms: \(stage.title)", [note])
        case .blocked(let note):
            setStage(jobID: jobID, index: index, state: .blocked, note: note)
            appendLog(jobID: jobID, LogLine(level: .warn, text: "\(stage.title): blocked — \(note)"))
            Diagnostics.warn(.pipeline, "stage BLOCKED after \(took) ms: \(stage.title)", [note])
        case .failed(let note):
            setStage(jobID: jobID, index: index, state: .failed, note: note)
            appendLog(jobID: jobID, LogLine(level: .bad, text: "\(stage.title): failed — \(note)"))
            Diagnostics.error(.pipeline, "stage FAILED after \(took) ms: \(stage.title)", [note])
        }
    }

    /// The line that becomes the build's blocker, or nil when the outcome let the run
    /// continue.
    private func blockerLine(for stage: BuildStage, outcome: BuildPipeline.StageOutcome) -> String? {
        switch outcome {
        case .blocked(let note), .failed(let note):
            return "\(stage.title): \(note)"
        case .done, .skipped:
            return nil
        }
    }

    private func setStageState(jobID: UUID, index: Int, state: StageState) {
        guard let jobIndex = builds.firstIndex(where: { $0.id == jobID }),
              builds[jobIndex].stages.indices.contains(index) else { return }
        builds[jobIndex].stages[index].state = state
    }

    private func setStage(jobID: UUID, index: Int, state: StageState, note: String) {
        guard let jobIndex = builds.firstIndex(where: { $0.id == jobID }),
              builds[jobIndex].stages.indices.contains(index) else { return }
        builds[jobIndex].stages[index].state = state
        builds[jobIndex].stages[index].note = note
    }

    private func appendLog(jobID: UUID, _ line: LogLine) {
        guard let jobIndex = builds.firstIndex(where: { $0.id == jobID }) else { return }
        builds[jobIndex].log.append(line)
    }

    private func finish(jobID: UUID, blocker: String?, cancelled: Bool) {
        guard let jobIndex = builds.firstIndex(where: { $0.id == jobID }) else { return }
        let job = builds[jobIndex]

        if cancelled {
            builds[jobIndex].status = .cancelled
        } else if let failure = job.conversionFailure {
            builds[jobIndex].status = .failed
            builds[jobIndex].blocker = failure
        } else if let blocker {
            builds[jobIndex].status = .blocked
            builds[jobIndex].blocker = blocker
        } else if job.stages.allSatisfy({ $0.state == .done || $0.state == .skipped }) {
            builds[jobIndex].status = .finished
            if let gameIndex = games.firstIndex(where: { $0.id == job.gameID }) {
                games[gameIndex].lastBuiltAt = Date()
                saveGames()
            }
        } else {
            builds[jobIndex].status = .failed
            builds[jobIndex].blocker = "A stage did not complete."
        }

        builds[jobIndex].finishedAt = Date()
        builds[jobIndex].outputPath = publishedIPA(for: jobID)
        if builds[jobIndex].status == .failed, let failure = builds[jobIndex].blocker {
            builds[jobIndex].log.append(LogLine(level: .bad, text: "Conversion failed: \(failure)"))
            Diagnostics.error(.pipeline, "Conversion failed", [failure])
        } else if let blocker {
            builds[jobIndex].log.append(LogLine(level: .warn, text: "Build stopped: \(blocker)"))
        }

        let finished = builds[jobIndex]
        Diagnostics.info(.pipeline, "Build \(finished.status.label.lowercased())")
        if let blocker { Diagnostics.warn(.pipeline, "Build stopped: \(blocker)") }
        for stage in finished.stages where stage.state != .done {
            Diagnostics.debug(.pipeline, "  \(stage.state.rawValue): \(stage.title)",
                              [stage.note ?? "(no note)"])
        }
        writeDiagnosticsReport(for: finished)

        saveBuilds()
        pruneBuilds()
    }

    /// Closes the streaming log and puts a header and a stage summary around it.
    ///
    /// The file already holds every event, written as they happened, so this reads it
    /// back rather than rebuilding it from the bounded in-memory tail — a long build
    /// has far more events than the tail keeps, and those are exactly the ones a
    /// failure at the end needs.
    private func writeDiagnosticsReport(for build: BuildJob) {
        let url = diagnosticsURL(for: build.id)
        Diagnostics.end()

        var header = Diagnostics.environment()
        header.insert("Game: \(build.gameName) (\(build.titleID.isEmpty ? "no title ID" : build.titleID))", at: 0)
        header.append("Status: \(build.status.label)")
        if let blocker = build.blocker { header.append("Stopped: \(blocker)") }
        if let output = build.outputPath { header.append("Output: \(output)") }
        if let finished = build.finishedAt {
            header.append("Duration: \(Int(finished.timeIntervalSince(build.startedAt))) s")
        }

        var footer = ["Stages:"]
        for stage in build.stages {
            footer.append("  [\(stage.state.rawValue)] \(stage.title)"
                + (stage.note.map { " — \($0)" } ?? ""))
        }

        // The events are copied in, not loaded.
        //
        // This used to read the whole log into a `String` and then join it into an
        // array of lines, which briefly held the log three times over: the file's
        // bytes, the decoded string, and the joined copy. The log is bounded at 64 MiB
        // (`Diagnostics.maxFileBytes`), and tripling that on a phone next to a running
        // build is exactly the sort of allocation jetsam kills. The events file is
        // streamed into the report in 1 MiB pieces instead, so peak memory is one chunk
        // whatever the log's size.
        let eventsURL = url.deletingLastPathComponent()
            .appendingPathComponent(url.lastPathComponent + ".events")
        let manager = FileManager.default
        let hadEvents = manager.fileExists(atPath: url.path)

        var head: [String] = ["SwitchForge diagnostics", "======================", ""]
        head.append(contentsOf: header)
        head.append("")
        head.append("--- events ---")

        var tail: [String] = [""]
        tail.append("--- summary ---")
        tail.append(contentsOf: footer)

        do {
            if hadEvents {
                // Move the raw log aside so the report can be written over its path
                // while its content is still readable. A failed write leaves the copy.
                try? manager.removeItem(at: eventsURL)
                try manager.moveItem(at: url, to: eventsURL)
            }

            guard manager.createFile(atPath: url.path, contents: nil) else {
                throw CocoaError(.fileWriteUnknown)
            }
            let out = try FileHandle(forWritingTo: url)
            defer { try? out.close() }

            try out.write(contentsOf: Data((head.joined(separator: "\n") + "\n").utf8))
            if hadEvents, let source = try? FileHandle(forReadingFrom: eventsURL) {
                defer { try? source.close() }
                // The last byte decides whether the summary would run into the final
                // event line. Seeking to the end would answer a different question.
                var lastByte: UInt8?
                while let chunk = try source.read(upToCount: Diagnostics.copyChunkSize), !chunk.isEmpty {
                    try out.write(contentsOf: chunk)
                    lastByte = chunk.last
                }
                if let lastByte, lastByte != 0x0A {
                    try out.write(contentsOf: Data("\n".utf8))
                }
            } else {
                try out.write(contentsOf: Data("(no events were recorded)\n".utf8))
            }
            try out.write(contentsOf: Data((tail.joined(separator: "\n") + "\n").utf8))
            try? out.close()
            try? manager.removeItem(at: eventsURL)
        } catch {
            // A log that cannot be finished must not fail the build it describes. If the
            // report could not be written, the raw log is put back so the evidence is
            // still there.
            if hadEvents, !manager.fileExists(atPath: url.path) {
                try? manager.moveItem(at: eventsURL, to: url)
            }
            lastError = "The detailed log could not be finished: \(error.localizedDescription)"
        }
    }

    /// Stops the running build.
    ///
    /// **What was wrong before.** This cancelled `runningTask`, set it to `nil` and marked
    /// the build cancelled — all immediately. But a stage runs its real work in
    /// `Task.detached`, which does not inherit cancellation, so the extraction carried on
    /// reading the disc and writing files while the screen said the build had stopped. And
    /// because the reference was cleared at once, `isBuilding` went false and a new build
    /// could start while the old one was still writing into its own folder.
    ///
    /// **What it does now.** It sets the token the work actually asks, which reaches the
    /// extraction at its next checkpoint, and cancels the task so the stage loop stops
    /// between stages. It does **not** clear `runningTask`: the build's own completion
    /// does that, guarded by its job ID, so the app never reports itself idle while work
    /// is still running, and a newer build can never have its reference cleared by an
    /// older one. The final status and the log's closing line are written by `finish`,
    /// which is the one place that knows the build has really ended.
    func cancelBuild() {
        guard let jobID = activeJobID else { return }
        activeToken?.cancel("the user stopped the build")
        runningTask?.cancel()
        if let index = builds.firstIndex(where: { $0.id == jobID }), builds[index].status == .running {
            builds[index].log.append(LogLine(
                level: .warn,
                text: "Stopping the build. The work in progress is asked to stop at its next checkpoint."
            ))
        }
        Diagnostics.warn(.pipeline, "Build cancellation requested by the user")
    }

    var isBuilding: Bool { runningTask != nil }

    func deleteBuild(_ build: BuildJob) {
        builds.removeAll { $0.id == build.id }
        if activeBuildID == build.id { activeBuildID = nil }
        // The build's folder holds its detailed log and its output, so deleting the
        // build deletes both rather than leaving gigabytes behind.
        try? FileManager.default.removeItem(
            at: layout.builds.appendingPathComponent(build.id.uuidString, isDirectory: true)
        )
        saveBuilds()
    }

    /// Records what a stage read out of the game's own bytes.
    ///
    /// Only ever called with values that came from a header or a module. Each is saved
    /// immediately, so the library shows it after a relaunch rather than only until the
    /// app is closed.
    private func record(_ facts: BuildPipeline.GameFacts, forGameID gameID: UUID) {
        guard let index = games.firstIndex(where: { $0.id == gameID }) else { return }
        var changed = false
        if let titleID = facts.titleID, !titleID.isEmpty, games[index].titleID != titleID {
            games[index].titleID = titleID
            changed = true
        }
        if let buildID = facts.moduleBuildID, !buildID.isEmpty, games[index].buildID != buildID {
            games[index].buildID = buildID
            changed = true
        }
        guard changed else { return }
        saveGames()
    }

    /// Build history is a convenience, not an archive: the last 20 jobs are kept so the
    /// app does not grow without limit on a phone.
    ///
    /// **The folders go with the records.** Trimming this array used to leave
    /// `Builds/<uuid>/` behind, so a phone kept every extraction and every game-data
    /// image of every build it had ever run — tens of gigabytes for a handful of games —
    /// while the screen said only twenty builds were kept.
    ///
    /// `BuildPruner` decides which records go, and it never names the active one. Only
    /// those folders are removed, only when they are a direct child of `Builds`, and off
    /// the main actor because a folder can hold gigabytes.
    private func pruneBuilds() {
        let dropped = BuildPruner.dropped(fromNewestFirst: builds.map { $0.id }, active: activeJobID)
        if !dropped.isEmpty {
            builds = Array(builds.prefix(BuildPruner.keep))

            let buildsRoot = layout.builds.standardizedFileURL
            let folders = dropped.map {
                buildsRoot.appendingPathComponent($0.uuidString, isDirectory: true)
            }
            Task.detached(priority: .utility) {
                for folder in folders {
                    // A path that is not a direct child of `Builds` is left alone rather
                    // than followed, so a damaged record cannot become a delete
                    // somewhere else.
                    let target = folder.standardizedFileURL
                    guard target.deletingLastPathComponent().path == buildsRoot.path else { continue }
                    try? FileManager.default.removeItem(at: target)
                }
            }
        }
        saveBuilds()
    }

    // MARK: - Log export

    func logText(for build: BuildJob) -> String {
        let formatter = ISO8601DateFormatter()
        var lines = [
            "SwitchForge build log",
            "Game: \(build.gameName)",
            "Started: \(formatter.string(from: build.startedAt))",
            "Status: \(build.status.label)",
            ""
        ]
        for stage in build.stages {
            lines.append("[\(stage.state.rawValue)] \(stage.title)")
            if let note = stage.note { lines.append("    \(note)") }
        }
        lines.append("")
        lines.append("--- log ---")
        for line in build.log {
            lines.append("\(formatter.string(from: line.at)) \(line.level.rawValue.uppercased()): \(line.text)")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Storage report

    func storageReport() async -> [StorageEntry] {
        let folders: [(String, URL)] = [
            ("Game files", layout.games),
            ("Builds", layout.builds),
            ("Keys", layout.keys),
            ("Cache", layout.cache)
        ]
        let available = DeviceStorage.available(at: layout.root)

        // Measured off the main actor: walking a folder of game dumps is
        // I/O-bound and can take a moment on a phone.
        let sizes = await Task.detached(priority: .utility) {
            folders.map { (name: $0.0, bytes: Self.size(of: $0.1)) }
        }.value

        var entries = sizes
            .map { StorageEntry(name: $0.name, bytes: $0.bytes, url: nil) }
            .sorted { $0.name < $1.name }
        entries.append(StorageEntry(name: "Free on device", bytes: available, url: nil))
        return entries
    }

    nonisolated static func size(of url: URL) -> Int64 {
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in enumerator {
            let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            if values?.isRegularFile == true { total += Int64(values?.fileSize ?? 0) }
        }
        return total
    }

    func clearBuilds() {
        try? FileManager.default.removeItem(at: layout.builds)
        try? layout.create()
        builds.removeAll()
        activeBuildID = nil
        saveBuilds()
    }

    func clearCache() {
        try? FileManager.default.removeItem(at: layout.cache)
        try? layout.create()
    }

    // MARK: - Persistence

    private func decode<T: Decodable>(_ type: T.Type, at url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    private func encode<T: Encodable>(_ value: T, to url: URL) throws {
        let data = try JSONEncoder().encode(value)
        try data.write(to: url, options: .atomic)
    }

    private func saveGames() {
        try? encode(games, to: layout.recordsURL)
    }

    private func saveBuilds() {
        try? encode(builds, to: layout.buildsURL)
    }
}

struct StorageEntry: Identifiable {
    var id: String { name }
    var name: String
    var bytes: Int64
    var url: URL?
}
