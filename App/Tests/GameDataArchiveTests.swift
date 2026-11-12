import XCTest
import Foundation
import CryptoKit

/// Tests for the game-data archive: the index, the shards, the manifest that covers
/// both, and the reader that a game's filesystem layer would use.
///
/// These build a synthetic extracted RomFS on disk, which is the same input the
/// archive stage gets in a real build: a `files/` tree plus the extraction's own
/// manifest. Nothing here needs a game, a key or a device.
final class GameDataArchiveTests: XCTestCase {

    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("gamedata-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    // MARK: - Fixtures

    /// A published RomFS extraction: `files/` with the given contents and the
    /// manifest that describes them, written the way the extractor writes it.
    @discardableResult
    private func makeExtraction(_ contents: [String: [UInt8]]) throws -> URL {
        let romfs = directory.appendingPathComponent("RomFS", isDirectory: true)
        let root = romfs.appendingPathComponent(RomFSExtractor.filesFolderName, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        var files: [RomFSExtractor.File] = []
        for (path, bytes) in contents.sorted(by: { $0.key < $1.key }) {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try Data(bytes).write(to: url)
            files.append(RomFSExtractor.File(
                path: path,
                bytes: bytes.count,
                sha256: SHA256.hash(data: Data(bytes)).map { String(format: "%02x", $0) }.joined()
            ))
        }

        var manifest = RomFSExtractor.Manifest(
            format: RomFSExtractor.manifestFormat,
            tool: RomFSExtractor.toolName,
            identity: "test-identity",
            packageName: "Synthetic.nsp",
            programID: "0100000000000000",
            sectionIndex: 1,
            sectionOffset: 0x4000,
            sectionLength: 0x10000,
            keyLabel: "key_area_key_application_00, CTR entry 2",
            cipher: "AES-CTR",
            romfsOffset: 0x200,
            imageLength: 0x8000,
            chunkSize: RomFSExtractor.chunkSize,
            ivfcBlocks: 4,
            ivfcBytes: 0x9000,
            files: files.sorted { $0.path < $1.path },
            totalBytes: files.reduce(0) { $0 + $1.bytes },
            digest: ""
        )
        manifest.digest = RomFSExtractor.digest(of: manifest)
        let data = try JSONEncoder().encode(manifest)
        try data.write(to: romfs.appendingPathComponent(RomFSExtractor.manifestName))
        return romfs
    }

    private func loadExtraction(_ romfs: URL) throws -> RomFSExtractor.Manifest {
        try RomFSExtractor.loadManifest(at: romfs)
    }

    private func archiveURL() -> URL {
        directory.appendingPathComponent("GameData", isDirectory: true)
    }

    // MARK: - Round trip

    func testEveryFileSurvivesTheRoundTripWithItsBytesIntact() throws {
        let contents: [String: [UInt8]] = [
            "System/Version.txt": Array("1.0.0".utf8),
            "data/b.bin": Array("second".utf8),
            "data/a.bin": Array("first".utf8),
            "data/nested/deep/leaf.dat": Array(repeating: 0x5A, count: 4000),
            "empty.bin": []
        ]
        let romfs = try makeExtraction(contents)
        let extraction = try loadExtraction(romfs)

        let result = try GameDataArchive.write(
            romFS: romfs, extraction: extraction, output: archiveURL(), shardSize: 4096
        )
        XCTAssertFalse(result.alreadyComplete)
        XCTAssertEqual(result.fileCount, contents.count)
        XCTAssertEqual(result.totalBytes, Int64(contents.values.reduce(0) { $0 + $1.count }))

        let reader = try GameDataArchive.open(at: archiveURL())
        XCTAssertEqual(reader.entries.count, contents.count)

        for (path, expected) in contents {
            let entry = try XCTUnwrap(reader.entry(path), "\(path) is not in the index")
            var read: [UInt8] = []
            try reader.stream(entry) { read.append(contentsOf: $0) }
            XCTAssertEqual(read, expected, "\(path) came back different")
        }
        XCTAssertNil(reader.entry("data/missing.bin"))
    }

    /// A path found by binary search over a sorted table must be found whatever the
    /// file order was on disk, including names that differ only after a long common
    /// prefix.
    func testEveryPathIsFoundByBinarySearch() throws {
        var contents: [String: [UInt8]] = [:]
        for index in 0..<200 {
            contents[String(format: "romfs/region/common/texture_%03d.bin", index)] = [UInt8(index & 0xFF)]
        }
        contents["romfs/region/common/texture_0.bin"] = [0xAA]
        contents["zzz"] = [1]
        contents["a"] = [2]
        let romfs = try makeExtraction(contents)

        _ = try GameDataArchive.write(
            romFS: romfs, extraction: try loadExtraction(romfs), output: archiveURL(), shardSize: 1 << 20
        )
        let reader = try GameDataArchive.open(at: archiveURL())
        for path in contents.keys {
            XCTAssertNotNil(reader.entry(path), "\(path) is not found")
        }
        XCTAssertEqual(reader.entries.map { $0.path }, reader.entries.map { $0.path }.sorted())
    }

    func testTheArchiveIsVerifiedBeforeItIsPublished() throws {
        let romfs = try makeExtraction(["a.txt": Array("hello".utf8)])
        let result = try GameDataArchive.write(
            romFS: romfs, extraction: try loadExtraction(romfs), output: archiveURL(), shardSize: 1 << 20
        )
        XCTAssertEqual(result.verifiedBytes, result.totalBytes)
        XCTAssertEqual(try GameDataArchive.verify(at: archiveURL()), result.totalBytes)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: GameDataArchive.manifestURL(in: archiveURL()).path
        ))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: GameDataArchive.indexURL(in: archiveURL()).path
        ))
    }

    /// A second run of the same extraction must not rewrite gigabytes: it re-checks
    /// the published archive and says so.
    func testASecondRunOfTheSameExtractionRewritesNothing() throws {
        let romfs = try makeExtraction(["a.txt": Array("hello".utf8), "b.txt": Array("there".utf8)])
        let extraction = try loadExtraction(romfs)

        _ = try GameDataArchive.write(
            romFS: romfs, extraction: extraction, output: archiveURL(), shardSize: 1 << 20
        )
        let indexBefore = try Data(contentsOf: GameDataArchive.indexURL(in: archiveURL()))

        let second = try GameDataArchive.write(
            romFS: romfs, extraction: extraction, output: archiveURL(), shardSize: 1 << 20
        )
        XCTAssertTrue(second.alreadyComplete)
        XCTAssertEqual(second.verifiedBytes, second.totalBytes)
        XCTAssertEqual(try Data(contentsOf: GameDataArchive.indexURL(in: archiveURL())), indexBefore)
    }

    /// A different shard size is a different archive, even though the bytes it holds
    /// are the same, so the cache must not be reused.
    func testADifferentShardSizeInvalidatesTheArchive() throws {
        let contents = (0..<20).reduce(into: [String: [UInt8]]()) { result, index in
            result[String(format: "f%02d.bin", index)] = Array(repeating: UInt8(index), count: 300)
        }
        let romfs = try makeExtraction(contents)
        let extraction = try loadExtraction(romfs)

        _ = try GameDataArchive.write(
            romFS: romfs, extraction: extraction, output: archiveURL(), shardSize: 4096
        )
        let second = try GameDataArchive.write(
            romFS: romfs, extraction: extraction, output: archiveURL(), shardSize: 8192
        )
        XCTAssertFalse(second.alreadyComplete, "a different shard size must not reuse the old archive")
        XCTAssertGreaterThan(second.shardCount, 1)
        XCTAssertEqual(try GameDataArchive.verify(at: archiveURL()), second.totalBytes)
    }

    // MARK: - Sharding

    /// Files are grouped, never split: one shard holds whole files, and a file
    /// bigger than the limit gets a shard of its own rather than being broken up.
    func testAShardHoldsWholeFilesAndOversizedFileGetsItsOwnShard() throws {
        var contents: [String: [UInt8]] = [
            "small1.bin": Array(repeating: 1, count: 100),
            "small2.bin": Array(repeating: 2, count: 100),
            "huge.bin": Array(repeating: 3, count: 5000),
            "small3.bin": Array(repeating: 4, count: 100)
        ]
        contents["empty.bin"] = []
        let romfs = try makeExtraction(contents)
        let result = try GameDataArchive.write(
            romFS: romfs, extraction: try loadExtraction(romfs), output: archiveURL(), shardSize: 1000
        )

        let manifest = try GameDataArchive.loadManifest(at: archiveURL())
        XCTAssertEqual(manifest.shards.count, result.shardCount)
        for shard in manifest.shards {
            let url = archiveURL().appendingPathComponent(shard.name)
            let size = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)
                .map { $0.int64Value } ?? -1
            XCTAssertEqual(size, shard.bytes, "\(shard.name) is not the size the manifest claims")
        }
        // 5000 bytes in 1000-byte shards cannot be split, so it is one 5000-byte
        // shard and the small files around it are packed.
        XCTAssertTrue(manifest.shards.contains { $0.bytes == 5000 })
        XCTAssertEqual(try GameDataArchive.verify(at: archiveURL()), result.totalBytes)
    }

    func testTooManyShardsIsRefusedBeforeAnythingIsWritten() throws {
        // 300 files of 1 byte with a 2-byte shard: one shard per file, past the cap.
        var contents: [String: [UInt8]] = [:]
        for index in 0..<(GameDataArchive.maxShards + 2) {
            contents[String(format: "f%04d", index)] = [UInt8(index & 0xFF)]
        }
        let romfs = try makeExtraction(contents)
        let extraction = try loadExtraction(romfs)

        XCTAssertThrowsError(
            try GameDataArchive.write(
                romFS: romfs, extraction: extraction, output: archiveURL(), shardSize: 2
            )
        ) { error in
            guard case GameDataArchive.Error.tooManyShards(let needed, let limit) = error else {
                return XCTFail("expected tooManyShards, got \(error)")
            }
            XCTAssertGreaterThan(needed, limit)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: archiveURL().path))
    }

    // MARK: - Refusals

    /// A file whose bytes no longer match the extraction manifest means the
    /// extracted folder is not the one that was verified, and nothing is published.
    func testAFileThatChangedSinceVerificationIsRefused() throws {
        let romfs = try makeExtraction(["a.txt": Array("hello".utf8)])
        let extraction = try loadExtraction(romfs)

        // Rewrite the file with the same length but different bytes.
        try Data("HELLO".utf8).write(to: romfs.appendingPathComponent("files/a.txt"))

        XCTAssertThrowsError(
            try GameDataArchive.write(
                romFS: romfs, extraction: extraction, output: archiveURL(), shardSize: 1 << 20
            )
        ) { error in
            guard case GameDataArchive.Error.sourceHashMismatch(let path, _, _) = error else {
                return XCTFail("expected sourceHashMismatch, got \(error)")
            }
            XCTAssertEqual(path, "a.txt")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: archiveURL().path))
    }

    func testAFileThatIsMissingIsRefused() throws {
        let romfs = try makeExtraction(["a.txt": Array("hello".utf8)])
        let extraction = try loadExtraction(romfs)
        try FileManager.default.removeItem(at: romfs.appendingPathComponent("files/a.txt"))

        XCTAssertThrowsError(
            try GameDataArchive.write(
                romFS: romfs, extraction: extraction, output: archiveURL(), shardSize: 1 << 20
            )
        ) { error in
            guard case GameDataArchive.Error.sourceMissing(let path) = error else {
                return XCTFail("expected sourceMissing, got \(error)")
            }
            XCTAssertEqual(path, "a.txt")
        }
    }

    func testAPathThatCouldEscapeTheArchiveFolderIsRefused() throws {
        let romfs = try makeExtraction(["a.txt": Array("hello".utf8)])
        var extraction = try loadExtraction(romfs)
        extraction.files = [
            RomFSExtractor.File(path: "../escape.txt", bytes: 1, sha256: String(repeating: "0", count: 64))
        ]
        XCTAssertThrowsError(
            try GameDataArchive.write(
                romFS: romfs, extraction: extraction, output: archiveURL(), shardSize: 1 << 20
            )
        ) { error in
            guard case GameDataArchive.Error.invalidPath(let path) = error else {
                return XCTFail("expected invalidPath, got \(error)")
            }
            XCTAssertEqual(path, "../escape.txt")
        }
    }

    func testAnExtractionWithNoFilesIsRefused() throws {
        let romfs = try makeExtraction([:])
        XCTAssertThrowsError(
            try GameDataArchive.write(
                romFS: romfs, extraction: try loadExtraction(romfs), output: archiveURL(), shardSize: 1 << 20
            )
        ) { error in
            guard case GameDataArchive.Error.noFiles = error else {
                return XCTFail("expected noFiles, got \(error)")
            }
        }
    }

    func testAnEditedManifestIsRefused() throws {
        let romfs = try makeExtraction(["a.txt": Array("hello".utf8)])
        _ = try GameDataArchive.write(
            romFS: romfs, extraction: try loadExtraction(romfs), output: archiveURL(), shardSize: 1 << 20
        )

        // Change a file count without touching the digest, as an edit would.
        let url = GameDataArchive.manifestURL(in: archiveURL())
        var text = try String(contentsOf: url, encoding: .utf8)
        text = text.replacingOccurrences(of: "\"fileCount\" : 1", with: "\"fileCount\" : 2")
        try text.write(to: url, atomically: true, encoding: .utf8)

        XCTAssertThrowsError(try GameDataArchive.loadManifest(at: archiveURL())) { error in
            guard case GameDataArchive.Error.archiveInvalid = error else {
                return XCTFail("expected archiveInvalid, got \(error)")
            }
        }
    }

    func testAnIndexThatDisagreesWithItsManifestIsRefused() throws {
        let romfs = try makeExtraction(["a.txt": Array("hello".utf8), "b.txt": Array("there".utf8)])
        _ = try GameDataArchive.write(
            romFS: romfs, extraction: try loadExtraction(romfs), output: archiveURL(), shardSize: 1 << 20
        )

        // Flip a byte in the index: its own hash no longer matches the manifest.
        let url = GameDataArchive.indexURL(in: archiveURL())
        let handle = try FileHandle(forUpdating: url)
        try handle.seek(toOffset: UInt64(GameDataArchive.headerSize + 8))
        try handle.write(contentsOf: Data([0xFF]))
        try handle.close()

        XCTAssertThrowsError(try GameDataArchive.verify(at: archiveURL())) { error in
            guard case GameDataArchive.Error.archiveInvalid = error else {
                return XCTFail("expected archiveInvalid, got \(error)")
            }
        }
    }

    func testAMissingShardIsReportedByName() throws {
        let romfs = try makeExtraction(["a.txt": Array("hello".utf8)])
        _ = try GameDataArchive.write(
            romFS: romfs, extraction: try loadExtraction(romfs), output: archiveURL(), shardSize: 1 << 20
        )
        try FileManager.default.removeItem(
            at: archiveURL().appendingPathComponent(GameDataArchive.shardName(0))
        )
        XCTAssertThrowsError(try GameDataArchive.verify(at: archiveURL())) { error in
            guard case GameDataArchive.Error.shardMissing(let name) = error else {
                return XCTFail("expected shardMissing, got \(error)")
            }
            XCTAssertEqual(name, GameDataArchive.shardName(0))
        }
    }

    /// A shard whose bytes were changed behind the archive's back must fail on the
    /// file that lives there, not on the whole archive.
    func testADamagedShardIsCaughtByTheFileThatLivesInIt() throws {
        let romfs = try makeExtraction(["a.txt": Array("hello".utf8)])
        _ = try GameDataArchive.write(
            romFS: romfs, extraction: try loadExtraction(romfs), output: archiveURL(), shardSize: 1 << 20
        )

        let shard = archiveURL().appendingPathComponent(GameDataArchive.shardName(0))
        let handle = try FileHandle(forUpdating: shard)
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: Data("J".utf8))
        try handle.close()

        XCTAssertThrowsError(try GameDataArchive.verify(at: archiveURL())) { error in
            guard case GameDataArchive.Error.verifyMismatch(let path, _, _) = error else {
                return XCTFail("expected verifyMismatch, got \(error)")
            }
            XCTAssertEqual(path, "a.txt")
        }
    }

    // MARK: - Cancellation and publication

    /// A cancelled run publishes nothing and leaves the staging folder behind, so a
    /// later run can start again rather than being told a half-archive is finished.
    func testACancelledRunPublishesNothing() throws {
        let romfs = try makeExtraction(["a.txt": Array("hello".utf8), "b.txt": Array("there".utf8)])
        var asked = 0
        XCTAssertThrowsError(
            try GameDataArchive.write(
                romFS: romfs,
                extraction: try loadExtraction(romfs),
                output: archiveURL(),
                shardSize: 1 << 20,
                isCancelled: { asked += 1; return asked > 1 }
            )
        ) { error in
            guard case GameDataArchive.Error.cancelled = error else {
                return XCTFail("expected cancelled, got \(error)")
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: archiveURL().path))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: GameDataArchive.manifestURL(in: archiveURL()).path
        ))
    }

    /// A previous good archive must survive a later run that fails.
    func testAFailedRunKeepsTheArchiveThatWasAlreadyThere() throws {
        let romfs = try makeExtraction(["a.txt": Array("hello".utf8)])
        _ = try GameDataArchive.write(
            romFS: romfs, extraction: try loadExtraction(romfs), output: archiveURL(), shardSize: 1 << 20
        )
        let goodIndex = try Data(contentsOf: GameDataArchive.indexURL(in: archiveURL()))

        // Make the next run fail part-way by removing the source file.
        try FileManager.default.removeItem(at: romfs.appendingPathComponent("files/a.txt"))
        XCTAssertThrowsError(
            try GameDataArchive.write(
                romFS: romfs,
                extraction: try loadExtraction(romfs),
                output: archiveURL(),
                shardSize: 4096
            )
        )
        XCTAssertEqual(try Data(contentsOf: GameDataArchive.indexURL(in: archiveURL())), goodIndex)
        XCTAssertEqual(try GameDataArchive.verify(at: archiveURL()), 5)
    }

    // MARK: - Bounded memory

    /// The reader streams: a file is handed over in pieces no larger than the chunk
    /// size, so a multi-gigabyte file never has to fit in memory.
    func testTheReaderHandsOverPiecesNoLargerThanTheChunkSize() throws {
        let big = [UInt8](repeating: 0x7F, count: GameDataArchive.chunkSize * 2 + 123)
        let romfs = try makeExtraction(["big.bin": big])
        _ = try GameDataArchive.write(
            romFS: romfs, extraction: try loadExtraction(romfs), output: archiveURL(), shardSize: 1 << 20
        )

        let reader = try GameDataArchive.open(at: archiveURL())
        let entry = try XCTUnwrap(reader.entry("big.bin"))
        var pieces = 0
        var total = 0
        try reader.stream(entry) { piece in
            XCTAssertLessThanOrEqual(piece.count, GameDataArchive.chunkSize)
            pieces += 1
            total += piece.count
        }
        XCTAssertEqual(total, big.count)
        XCTAssertEqual(pieces, 3)
    }
}
