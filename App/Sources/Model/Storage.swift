import Foundation

/// The app's storage, and the only place that knows where files live.
struct StorageLayout {
    var root: URL

    var games: URL { root.appendingPathComponent("Games", isDirectory: true) }
    var builds: URL { root.appendingPathComponent("Builds", isDirectory: true) }
    var keys: URL { root.appendingPathComponent("Keys", isDirectory: true) }
    var cache: URL { root.appendingPathComponent("Cache", isDirectory: true) }

    var recordsURL: URL { root.appendingPathComponent("library.json") }
    var buildsURL: URL { root.appendingPathComponent("builds.json") }

    func create() throws {
        let manager = FileManager.default
        for folder in [root, games, builds, keys, cache] {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        }
    }

    func folder(for game: GameRecord) -> URL {
        games.appendingPathComponent(game.folderName, isDirectory: true)
    }
}

enum StorageError: LocalizedError {
    case notEnoughSpace(needed: Int64, available: Int64)

    var errorDescription: String? {
        switch self {
        case .notEnoughSpace(let needed, let available):
            return "Not enough free space: the next stage needs about \(ByteText.string(needed)) "
                + "and only \(ByteText.string(available)) is available."
        }
    }
}

enum ByteText {
    static func string(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        // No allowedUnits restriction: a 40 KB key file should read as 40 KB,
        // not as 0 MB.
        return formatter.string(fromByteCount: bytes)
    }
}

enum DeviceStorage {
    /// Free space on the volume that holds a URL, which is what a build needs to
    /// know before it writes gigabytes of intermediate files.
    static func available(at url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        if let capacity = values?.volumeAvailableCapacityForImportantUsage { return Int64(capacity) }
        let fallback = try? FileManager.default.attributesOfFileSystem(forPath: url.path)
        return (fallback?[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
    }
}
