import Foundation
import SwiftUI

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var games: [GameRecord] = []
    @Published private(set) var builds: [BuildJob] = []
    @Published private(set) var keySummary: KeyFileSummary?
    @Published var activeBuildID: UUID?
    @Published var lastError: String?

    private(set) var layout = StorageLayout(
        root: URL.documentsDirectory.appendingPathComponent("SwitchForge", isDirectory: true)
    )

    /// The job currently being written to. Held separately from `builds` so a
    /// stage update is one array write rather than a lookup per log line.
    private var runningTask: Task<Void, Never>?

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
        }
        saveBuilds()
        keySummary = decode(KeyFileSummary.self, at: layout.keys.appendingPathComponent("keys.json"))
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
        name = name.trimmingCharacters(in: .whitespaces)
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

        runningTask = Task { [weak self] in
            guard let self else { return }
            await self.execute(jobID: jobID, game: game, kind: kind)
            await MainActor.run { self.runningTask = nil }
        }
    }

    private func execute(jobID: UUID, game: GameRecord, kind: PipelineKind) async {
        let context = BuildPipeline.Context(
            layout: layout,
            game: game,
            keySummary: keySummary,
            kind: kind,
            jobID: jobID
        )

        var blocked: String?

        for index in 0..<stageCount(of: jobID) {
            if Task.isCancelled { break }

            // A blocked stage stops the run: later stages depend on it, and
            // pretending to continue would produce a misleading progress bar.
            if blocked != nil {
                setStageState(jobID: jobID, index: index, state: .skipped)
                continue
            }

            setStageState(jobID: jobID, index: index, state: .running)
            let stage = stage(at: index, of: jobID)
            appendLog(jobID: jobID, LogLine(text: "\(stage.title): \(stage.detail)"))

            let outcome = await BuildPipeline.run(stage: stage, context: context) { line in
                Task { @MainActor [weak self] in self?.appendLog(jobID: jobID, line) }
            }

            switch outcome {
            case .done(let note):
                setStage(jobID: jobID, index: index, state: .done, note: note)
                appendLog(jobID: jobID, LogLine(level: .good, text: "\(stage.title): \(note)"))
            case .skipped(let note):
                setStage(jobID: jobID, index: index, state: .skipped, note: note)
                appendLog(jobID: jobID, LogLine(level: .warn, text: "\(stage.title): \(note)"))
            case .blocked(let note):
                setStage(jobID: jobID, index: index, state: .blocked, note: note)
                appendLog(jobID: jobID, LogLine(level: .warn, text: "\(stage.title): blocked — \(note)"))
                blocked = "\(stage.title): \(note)"
            case .failed(let note):
                setStage(jobID: jobID, index: index, state: .failed, note: note)
                appendLog(jobID: jobID, LogLine(level: .bad, text: "\(stage.title): failed — \(note)"))
                blocked = "\(stage.title): \(note)"
            }
        }

        finish(jobID: jobID, blocker: blocked)
    }

    private func stageCount(of jobID: UUID) -> Int {
        builds.first { $0.id == jobID }?.stages.count ?? 0
    }

    private func stage(at index: Int, of jobID: UUID) -> BuildStage {
        builds.first { $0.id == jobID }?.stages[index] ?? BuildStage(id: "unknown", title: "Unknown", detail: "")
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

    private func finish(jobID: UUID, blocker: String?) {
        guard let jobIndex = builds.firstIndex(where: { $0.id == jobID }) else { return }
        let job = builds[jobIndex]

        if Task.isCancelled {
            builds[jobIndex].status = .cancelled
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
        if let blocker {
            builds[jobIndex].log.append(LogLine(level: .warn, text: "Build stopped: \(blocker)"))
        }
        saveBuilds()
        pruneBuilds()
    }

    func cancelBuild() {
        runningTask?.cancel()
        runningTask = nil
        if let id = activeBuildID, let index = builds.firstIndex(where: { $0.id == id }),
           builds[index].status == .running {
            builds[index].status = .cancelled
            builds[index].finishedAt = Date()
            builds[index].log.append(LogLine(level: .warn, text: "Build cancelled."))
            saveBuilds()
        }
    }

    var isBuilding: Bool { runningTask != nil }

    func deleteBuild(_ build: BuildJob) {
        builds.removeAll { $0.id == build.id }
        if activeBuildID == build.id { activeBuildID = nil }
        saveBuilds()
    }

    /// Build history is a convenience, not an archive: the last 20 jobs are
    /// kept so the app does not grow without limit on a phone.
    private func pruneBuilds() {
        if builds.count > 20 { builds = Array(builds.prefix(20)) }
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
