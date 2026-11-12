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
                BuildStage(id: "data", title: "Write the game data archive", detail: "Pack the extracted game data into an index and shards, verify every file against it and publish it for import through Files."),
                BuildStage(id: "rewrite", title: "Rewrite game modules", detail: "Patch the Switch modules so they run on the host in place of Horizon."),
                BuildStage(id: "split", title: "Split and translate shaders", detail: "Find every shader program and translate its GPU code to SPIR-V, then to MSL."),
                BuildStage(id: "metal", title: "Compile Metal libraries", detail: "Compile each MSL source into a Metal library on the device."),
                BuildStage(id: "link", title: "Link the host executable", detail: "Write the game's code into a Mach-O and link the host against it."),
                BuildStage(id: "package", title: "Package the IPA", detail: "Write Payload/SwitchForge.app, ad-hoc sign the executable and zip the IPA.")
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
    /// Shaders only, which the prototype can genuinely complete.
    case shaderLab
}
