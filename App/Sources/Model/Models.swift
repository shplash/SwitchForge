import Foundation

/// Where an imported game lives and what we know about its files.
struct GameRecord: Identifiable, Codable, Hashable {
    var id = UUID()
    var titleID: String
    var name: String
    var version: String
    var buildID: String
    var importedAt = Date()
    var lastBuiltAt: Date?
    var files: [GameFile]
    var notes: [String]

    /// The folder inside `Documents/Games` that holds this game's packages.
    var folderName: String { id.uuidString }

    var totalBytes: Int64 { files.reduce(0) { $0 + $1.size } }

    var compatibility: Compatibility {
        if notes.contains(where: { $0.contains("provisional") }) { return .provisional }
        if notes.contains(where: { $0.contains("no profile") }) { return .unknown }
        return .registered
    }
}

enum Compatibility: String, Codable {
    case registered
    case provisional
    case unknown
}

struct GameFile: Identifiable, Codable, Hashable {
    var id = UUID()
    var relativePath: String
    var size: Int64
    var kind: PackageKind
    var summary: String
}

/// A package container we recognise by its own header, never by its extension.
enum PackageKind: String, Codable, CaseIterable {
    case nsp
    case xci
    case nsz
    case xcz
    case nup
    case unknown

    var label: String {
        switch self {
        case .nsp: return "NSP"
        case .xci: return "XCI"
        case .nsz: return "NSZ"
        case .xcz: return "XCZ"
        case .nup: return "NUP"
        case .unknown: return "Unknown"
        }
    }

    var role: String {
        switch self {
        case .nsp, .xci, .nsz, .xcz: return "Switch package"
        case .nup: return "Switch 2 container"
        case .unknown: return "Not a package"
        }
    }
}

/// One build, with the stages the pipeline really executes.
struct BuildJob: Identifiable, Codable {
    var id = UUID()
    var gameID: UUID
    var gameName: String
    var titleID: String
    var startedAt = Date()
    var finishedAt: Date?
    var status: BuildStatus = .running
    var stages: [BuildStage]
    var log: [LogLine] = []
    var outputPath: String?
    var blocker: String?

    var finishedStageCount: Int { stages.filter { $0.state == .done }.count }

    var conversionFailure: String? {
        guard status != .cancelled else { return nil }
        if let failed = stages.first(where: { $0.state == .failed }) {
            return "\(failed.title): \(failed.note ?? "The stage failed.")"
        }
        guard !stages.contains(where: { $0.state == .blocked }) else { return nil }
        if let missing = stages.first(where: {
            ($0.id == "link" || $0.id == "package") && $0.state == .skipped
        }) {
            return "\(missing.title): \(missing.note ?? "Game code was not produced.") "
                + "A base-app fallback is not a successful game conversion."
        }
        return nil
    }

    var progress: Double {
        guard !stages.isEmpty else { return 0 }
        let total = Double(stages.count)
        let done = stages.reduce(0.0) { partial, stage in
            switch stage.state {
            case .done, .failed, .blocked, .skipped: return partial + 1
            case .running: return partial + 0.5
            case .pending: return partial
            }
        }
        return min(1, done / total)
    }
}

enum BuildStatus: String, Codable {
    case running
    case finished
    case blocked
    case failed
    case cancelled

    var label: String {
        switch self {
        case .running: return "Building"
        case .finished: return "Finished"
        case .blocked: return "Blocked"
        case .failed: return "Failed"
        case .cancelled: return "Cancelled"
        }
    }
}

struct BuildStage: Identifiable, Codable, Hashable {
    var id: String
    var title: String
    var detail: String
    var state: StageState = .pending
    var note: String?
}

enum StageState: String, Codable {
    case pending
    case running
    case done
    case skipped
    case blocked
    case failed
}

struct LogLine: Identifiable, Codable, Hashable {
    var id = UUID()
    var at = Date()
    var level: Level = .info
    var text: String

    enum Level: String, Codable {
        case info
        case good
        case warn
        case bad
    }
}

/// The stages of the conversion, in the order the backend attempts them.
enum StageCatalog {
    static func stages(for kind: PipelineKind) -> [BuildStage] {
        switch kind {
        case .conversion:
            return [
                BuildStage(id: "import", title: "Read game files", detail: "Check the containers' headers, list their contents and total the sizes."),
                BuildStage(id: "keys", title: "Check keys", detail: "Confirm the supplied prod.keys opens the newest key generation the game needs."),
                BuildStage(id: "extract", title: "Extract game modules", detail: "Decrypt the Program NCA's ExeFS, check it against the section's own hash and write its modules out."),
                BuildStage(id: "romfs", title: "Extract game data", detail: "Decrypt the Program NCA's RomFS, verify every IVFC level and write the game's files out."),
                // Before the code stages, because it depends only on the extraction
                // and because it is the step that lets a 15 GB game install: the
                // archive is imported through Files, not carried inside the IPA.
                BuildStage(id: "data", title: "Write the game data image", detail: "Pack the extracted game data into one indexed image, verify every file against it and publish it for import through Files."),
                BuildStage(id: "rewrite", title: "Rewrite game modules", detail: "Patch the Switch modules so they run on the host in place of Horizon."),
                BuildStage(id: "split", title: "Split and translate shaders", detail: "Find the game's shader programs in its own files and package them for translation. The translation itself is not built: turning NVN machine code into MSL needs a C#/.NET compiler this app cannot run."),
                BuildStage(id: "metal", title: "Compile Metal libraries", detail: "Compile each MSL source into a Metal library on the device."),
                BuildStage(id: "link", title: "Link the host executable", detail: "Write the game's code into a Mach-O and link the host against it."),
                // "ad-hoc sign the executable" used to be in this line, and the
                // packager does not sign anything: `IPAPackager` writes the bundle and
                // reads it back, and signing is the sideloader's step. A stage
                // description is what a person reads on the build screen, so it must
                // not promise a step the code does not perform.
                BuildStage(id: "package", title: "Package the IPA", detail: "Write Payload/<App>.app and zip it, then read the archive back to prove it holds what was written.")
            ]
        case .shaderLab:
            return [
                BuildStage(id: "import", title: "Read game files", detail: "Check the containers' headers and list their contents."),
                BuildStage(id: "split", title: "Split and translate shaders", detail: "Find shader programs and translate them to MSL."),
                BuildStage(id: "metal", title: "Compile Metal libraries", detail: "Compile the MSL with the device's own Metal compiler.")
            ]
        }
    }
}

enum PipelineKind: String, Codable {
    /// The full conversion: a game dump in, an installable IPA out.
    case conversion
    /// Shaders only.
    ///
    /// **This cannot complete either, and used to say it could.** The comment here read
    /// "which the prototype can genuinely complete", and the pipeline it selects ends
    /// at a split stage that reports `.blocked` because upstream's splitter is a
    /// committed native binary an iOS app cannot run. A kind that exists to show a
    /// green run it cannot produce is the same dishonesty as a stage claiming `.done`
    /// without its output, so the wording now matches what the stage reports: this is a
    /// shorter run for inspecting shaders once the splitter exists, not a working
    /// pipeline today.
    case shaderLab
}

/// Which build records a prune drops, and which it must not.
///
/// Split out of `AppModel` so the rule can be tested: the app-side version also deletes
/// the folders, and deleting the wrong one would destroy a running build's output or the
/// game data a person is waiting on.
enum BuildPruner {

    /// The number of build records the app keeps.
    static let keep = 20

    /// The IDs to drop, from a list ordered newest first.
    ///
    /// - The active job is never dropped, even when it is older than the cut: it is
    ///   still writing, and its folder holds the output in progress.
    /// - Nothing is dropped while the list is at or under the limit, so an ordinary run
    ///   touches no folder at all.
    static func dropped(fromNewestFirst ids: [UUID], active: UUID?, keep limit: Int = keep) -> [UUID] {
        guard limit >= 0, ids.count > limit else { return [] }
        return ids.suffix(ids.count - limit).filter { $0 != active }
    }
}
