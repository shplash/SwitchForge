import Darwin
import Foundation

struct InstalledGameManifest: Codable, Equatable {
    static let fileName = "switchforge-game.json"
    static let supportedSchemaVersion = 1

    var schemaVersion: Int
    var gameID: UUID
    var titleID: String
    var name: String
    var version: String
    var buildID: String
    var modules: [Module]
    var gateCount: UInt32
    var codeSHA256: String
    var gateSHA256: String
    var romFSIdentity: String

    struct Module: Codable, Equatable {
        var name: String
        var buildID: String

        init(name: String, buildID: String) {
            self.name = name
            self.buildID = buildID
        }
    }

    enum Failure: LocalizedError {
        case invalid(String)
        case unsupportedSchema(Int)
        case imageDoesNotMatch
        case destinationExists
        case fileOperation(String)

        var errorDescription: String? {
            switch self {
            case .invalid(let reason):
                return "The installed game manifest is invalid: \(reason)"
            case .unsupportedSchema(let version):
                return "The installed game manifest uses unsupported schema version \(version)."
            case .imageDoesNotMatch:
                return "This DMROMFS1 image does not match the installed build's RomFS identity."
            case .destinationExists:
                return "Documents/romfs.img already exists. Choose Replace game data to replace it explicitly."
            case .fileOperation(let reason):
                return "The game-data image could not be installed: \(reason)"
            }
        }
    }

    enum DataStatus: Equatable {
        case notImported
        case matchesBuild
        case differentBuild
        case invalid(String)

        var label: String {
            switch self {
            case .notImported:
                return "Not imported"
            case .matchesBuild:
                return "Matches this build"
            case .differentBuild:
                return "Does not match this build"
            case .invalid(let reason):
                return "Cannot verify image: \(reason)"
            }
        }
    }

    var gameRecord: GameRecord {
        GameRecord(
            id: gameID,
            titleID: titleID,
            name: name,
            version: version,
            buildID: buildID,
            files: [],
            notes: []
        )
    }

    init(
        game: GameRecord,
        modules: [Module],
        gateCount: UInt32,
        codeSHA256: String,
        gateSHA256: String,
        romFSIdentity: String
    ) {
        schemaVersion = Self.supportedSchemaVersion
        gameID = game.id
        titleID = game.titleID
        name = game.name
        version = game.version
        buildID = game.buildID
        self.modules = modules
        self.gateCount = gateCount
        self.codeSHA256 = codeSHA256
        self.gateSHA256 = gateSHA256
        self.romFSIdentity = romFSIdentity
    }

    func validate() throws {
        guard schemaVersion == Self.supportedSchemaVersion else {
            throw Failure.unsupportedSchema(schemaVersion)
        }
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Failure.invalid("the game name is empty")
        }
        guard titleID.isEmpty || Self.isHex(titleID, count: 16) else {
            throw Failure.invalid("the title ID must be empty or 16 hexadecimal characters")
        }
        guard buildID.isEmpty || Self.isHex(buildID, count: 32) else {
            throw Failure.invalid("the game build ID must be empty or 32 hexadecimal characters")
        }
        guard !modules.isEmpty, modules.count <= 64 else {
            throw Failure.invalid("the module list must contain 1 to 64 modules")
        }
        var moduleNames = Set<String>()
        for module in modules {
            let bytes = Array(module.name.utf8)
            let permitted = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-".utf8)
            guard !bytes.isEmpty, bytes.count <= 15, bytes.allSatisfy(permitted.contains) else {
                throw Failure.invalid("module names must be 1 to 15 safe ASCII characters")
            }
            guard moduleNames.insert(module.name.lowercased()).inserted else {
                throw Failure.invalid("the module list contains a duplicate name")
            }
            guard Self.isHex(module.buildID, count: 32),
                  module.buildID.contains(where: { $0 != "0" }) else {
                throw Failure.invalid("each module needs a non-zero 32-character hexadecimal build ID")
            }
        }
        guard Self.isHex(codeSHA256, count: 64), Self.isHex(gateSHA256, count: 64) else {
            throw Failure.invalid("the reserved code and gate sections need 64-character SHA-256 hashes")
        }
        let identity: RomFSIdentity.Value
        do {
            identity = try RomFSIdentity.parse(romFSIdentity)
        } catch {
            throw Failure.invalid("the RomFS identity cannot be parsed: \(error.localizedDescription)")
        }
        guard identity.size >= UInt64(GameDataArchive.headerSize) else {
            throw Failure.invalid("the RomFS identity describes an image smaller than its header")
        }
        guard identity.title == RomFSIdentity.Value.clean(titleID),
              identity.version == RomFSIdentity.Value.clean(version),
              identity.build == RomFSIdentity.Value.clean(buildID) else {
            throw Failure.invalid("the RomFS identity metadata does not match the game record")
        }
    }

    static func load(from bundleURL: URL) throws -> InstalledGameManifest? {
        let url = bundleURL.appendingPathComponent(fileName, isDirectory: false)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            let manifest = try JSONDecoder().decode(InstalledGameManifest.self, from: Data(contentsOf: url))
            try manifest.validate()
            return manifest
        } catch let error as Failure {
            throw error
        } catch {
            throw Failure.invalid(error.localizedDescription)
        }
    }

    @discardableResult
    func write(to folderURL: URL) throws -> URL {
        try validate()
        let manager = FileManager.default
        try manager.createDirectory(at: folderURL, withIntermediateDirectories: true)
        let url = folderURL.appendingPathComponent(Self.fileName, isDirectory: false)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        do {
            try encoder.encode(self).write(to: url, options: .atomic)
        } catch {
            throw Failure.fileOperation(error.localizedDescription)
        }
        return url
    }

    static func embeddedModules(in code: Data) throws -> (modules: [Module], gateCount: UInt32) {
        try code.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            guard let base = buffer.baseAddress else {
                throw Failure.invalid("the embedded module index is empty")
            }
            var index = SFModuleIndexV3()
            if let error = sf_module_index_v3_read(
                base.assumingMemoryBound(to: UInt8.self), buffer.count, &index
            ) {
                throw Failure.invalid("the embedded module index could not be read: \(String(cString: error))")
            }
            let moduleCount = Int(index.count)
            let gateCount = index.gate_count
            let modules = withUnsafeBytes(of: &index.modules) { records in
                (0..<moduleCount).map { i -> Module in
                    var module = records.load(
                        fromByteOffset: i * MemoryLayout<SFModuleV3>.stride,
                        as: SFModuleV3.self
                    )
                    let name = withUnsafeBytes(of: &module.name) {
                        String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
                    }
                    let buildID = withUnsafeBytes(of: &module.build_id) {
                        $0.map { String(format: "%02x", $0) }.joined()
                    }
                    return Module(name: name, buildID: buildID)
                }
            }
            return (modules: modules, gateCount: gateCount)
        }
    }

    static func imageMatches(_ imageURL: URL, expectedIdentity: String) throws -> Bool {
        let expected: RomFSIdentity.Value
        let actual: RomFSIdentity.Value
        do {
            expected = try RomFSIdentity.parse(expectedIdentity)
            actual = try RomFSIdentity.parse(GameDataArchive.identityLine(of: imageURL))
        } catch {
            throw Failure.invalid("the RomFS image identity could not be read: \(error.localizedDescription)")
        }
        return RomFSIdentity.same(expected, actual)
    }

    static func dataStatus(at imageURL: URL, expectedIdentity: String) -> DataStatus {
        guard FileManager.default.fileExists(atPath: imageURL.path) else { return .notImported }
        do {
            return try imageMatches(imageURL, expectedIdentity: expectedIdentity) ? .matchesBuild : .differentBuild
        } catch {
            return .invalid(error.localizedDescription)
        }
    }

    static func importRomFS(
        from sourceURL: URL,
        to destinationURL: URL,
        expectedIdentity: String,
        replacingExisting: Bool
    ) throws {
        let scoped = sourceURL.startAccessingSecurityScopedResource()
        defer { if scoped { sourceURL.stopAccessingSecurityScopedResource() } }
        let manager = FileManager.default
        let sourceValues = try sourceURL.resourceValues(forKeys: [.isRegularFileKey])
        guard sourceValues.isRegularFile == true else {
            throw Failure.invalid("select a DMROMFS1 image file, not a folder")
        }
        if manager.fileExists(atPath: destinationURL.path), !replacingExisting {
            throw Failure.destinationExists
        }
        guard try imageMatches(sourceURL, expectedIdentity: expectedIdentity) else {
            throw Failure.imageDoesNotMatch
        }
        try manager.createDirectory(
            at: destinationURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let temporaryURL = destinationURL.deletingLastPathComponent()
            .appendingPathComponent(".\(destinationURL.lastPathComponent).\(UUID().uuidString).part")
        defer { try? manager.removeItem(at: temporaryURL) }
        guard manager.createFile(atPath: temporaryURL.path, contents: nil) else {
            throw Failure.fileOperation("a temporary file could not be created")
        }
        do {
            let input = try FileHandle(forReadingFrom: sourceURL)
            let output = try FileHandle(forWritingTo: temporaryURL)
            defer {
                try? input.close()
                try? output.close()
            }
            while let chunk = try input.read(upToCount: GameDataArchive.chunkSize), !chunk.isEmpty {
                try output.write(contentsOf: chunk)
            }
            try output.synchronize()
        } catch {
            throw Failure.fileOperation(error.localizedDescription)
        }
        guard try imageMatches(temporaryURL, expectedIdentity: expectedIdentity) else {
            throw Failure.imageDoesNotMatch
        }
        if manager.fileExists(atPath: destinationURL.path), !replacingExisting {
            throw Failure.destinationExists
        }
        let result = temporaryURL.path.withCString { source in
            destinationURL.path.withCString { destination in
                Darwin.rename(source, destination)
            }
        }
        guard result == 0 else {
            if errno == ENOENT {
                throw Failure.fileOperation("the source image disappeared while it was being imported")
            }
            throw Failure.fileOperation(String(cString: strerror(errno)))
        }
    }

    private static func isHex(_ value: String, count: Int) -> Bool {
        guard value.utf8.count == count else { return false }
        let allowed = Set("0123456789abcdefABCDEF".utf8)
        return value.utf8.allSatisfy(allowed.contains)
    }
}
