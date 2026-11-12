import XCTest
import Foundation
import CryptoKit

/// Tests for the game-data image: the `DMROMFS1` index, the entry table, the
/// identity line the host compares, and the reader a filesystem layer would use.
///
/// These build a synthetic extracted RomFS on disk, which is the same input the
/// image stage gets in a real build: a `files/` tree plus the extraction's own
/// manifest. Nothing here needs a game, a key or a device.
///
/// The format is upstream's, so the expectations are upstream's too: the index is
/// last, entries are breadth-first with each directory's children sorted by name
/// bytes, and the identity is FNV-1a 64 over the header and index. The identity is
/// recomputed here from the description in `dm/tools/romfs_image.py`, independently
/// of the code under test.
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
        try JSONEncoder().encode(manifest)
            .write(to: romfs.appendingPathComponent(RomFSExtractor.manifestName))
        return romfs
    }

    /// The manifest a published extraction carries. Named so that a local variable can
    /// be called `extraction` without shadowing this call.
    private func published(_ romfs: URL) throws -> RomFSExtractor.Manifest {
        try RomFSExtractor.loadManifest(at: romfs)
    }

    private func output() -> URL {
        directory.appendingPathComponent("GameData", isDirectory: true)
    }

    private func writeImage(_ romfs: URL, isCancelled: @escaping () -> Bool = { false }) throws
        -> GameDataArchive.Result
    {
        try GameDataArchive.write(
            romFS: romfs,
            extraction: try published(romfs),
            output: output(),
            isCancelled: isCancelled
        )
    }

    /// The raw bytes of the published image.
    private func imageBytes() throws -> [UInt8] {
        [UInt8](try Data(contentsOf: GameDataArchive.imageURL(in: output())))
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
        let result = try writeImage(romfs)

        XCTAssertFalse(result.alreadyComplete)
        XCTAssertEqual(result.fileCount, contents.count)
        XCTAssertEqual(result.totalBytes, Int64(contents.values.reduce(0) { $0 + $1.count }))
        XCTAssertEqual(result.verifiedBytes, result.totalBytes)

        let image = try GameDataArchive.open(at: output())
        for (path, expected) in contents {
            let entry = try XCTUnwrap(image.entry(path), "\(path) is not in the index")
            XCTAssertFalse(entry.isDirectory, "\(path) came back as a directory")
            var read: [UInt8] = []
            try image.stream(entry) { read.append(contentsOf: $0) }
            XCTAssertEqual(read, expected, "\(path) came back different")
        }
        XCTAssertNil(image.entry("data/missing.bin"))
        XCTAssertNil(image.entry("nothing/at/all"))
    }

    /// A file inside `data` must be found as `data/b.bin`, not `datab.bin`, and a
    /// nested file must be found through two directory runs.
    func testNestedPathsAreFoundThroughEveryLevel() throws {
        let romfs = try makeExtraction([
            "data/b.bin": [1],
            "data/sub/deeper/c.bin": [2],
            "data/sub/d.bin": [3],
            "other/e.bin": [4]
        ])
        _ = try writeImage(romfs)

        let image = try GameDataArchive.open(at: output())
        XCTAssertEqual(try XCTUnwrap(image.entry("data/b.bin")).size, 1)
        XCTAssertEqual(try XCTUnwrap(image.entry("data/sub/deeper/c.bin")).size, 1)
        XCTAssertEqual(try XCTUnwrap(image.entry("data/sub/d.bin")).size, 1)
        XCTAssertEqual(try XCTUnwrap(image.entry("other/e.bin")).size, 1)

        let names = image.children(of: "data").map { $0.name }.sorted()
        XCTAssertEqual(names, ["b.bin", "sub"])
        XCTAssertTrue(try XCTUnwrap(image.entry("data/sub")).isDirectory)
        XCTAssertEqual(image.children(of: "data/sub").map { $0.name }.sorted(), ["d.bin", "deeper"])
    }

    /// A path found by binary search over a sorted run must be found whatever the
    /// file order was, including names that share a long prefix.
    func testEveryPathIsFoundByBinarySearch() throws {
        var contents: [String: [UInt8]] = [:]
        for index in 0..<200 {
            contents[String(format: "romfs/region/common/texture_%03d.bin", index)] = [UInt8(index & 0xFF)]
        }
        contents["romfs/region/common/texture_0.bin"] = [0xAA]
        contents["zzz"] = [1]
        contents["a"] = [2]
        let romfs = try makeExtraction(contents)
        _ = try writeImage(romfs)

        let image = try GameDataArchive.open(at: output())
        for path in contents.keys {
            XCTAssertNotNil(image.entry(path), "\(path) is not found")
        }
        let names = image.children(of: "romfs/region/common").map { $0.name }
        XCTAssertEqual(names, names.sorted(), "a directory's children must be in name order")
    }

    // MARK: - The format upstream reads

    /// The header is 32 bytes, the index is last, and the sizes in the header are the
    /// ones the file really has.
    func testTheImageHeaderDescribesTheFileItIsIn() throws {
        let romfs = try makeExtraction(["a.txt": Array("hello".utf8), "b/c.txt": Array("there".utf8)])
        let result = try writeImage(romfs)
        let bytes = try imageBytes()

        XCTAssertEqual(Array(bytes[0..<8]), Array("DMROMFS1".utf8))
        let indexOffset = littleEndian64(bytes, 8)
        let indexSize = littleEndian64(bytes, 16)
        let entries = littleEndian64(bytes, 24)
        XCTAssertEqual(Int(indexOffset + indexSize), bytes.count, "the index must be the last thing in the file")
        XCTAssertEqual(Int64(bytes.count), result.imageBytes)
        XCTAssertEqual(Int64(indexSize), result.indexBytes)
        XCTAssertEqual(Int(entries), result.entryCount)

        // Entry 0 is the root: a directory with no name, and its children are the
        // run that starts at entry 1.
        let index = Array(bytes[Int(indexOffset)..<(Int(indexOffset) + Int(indexSize))])
        XCTAssertEqual(littleEndian64(index, 0), 1, "the root's first child")
        XCTAssertEqual(littleEndian64(index, 8), 2, "the root has two children: a.txt and b")
        XCTAssertEqual(index[22], 0, "the root is a directory")
        XCTAssertEqual(littleEndian16(index, 20), 0, "the root's name is empty")
    }

    /// Entries are breadth-first with each directory's children sorted by name bytes,
    /// which is what makes a component lookup a binary search.
    func testEntriesAreBreadthFirstAndChildrenSorted() throws {
        let romfs = try makeExtraction([
            "z/zeta": [1],
            "a/alpha": [2],
            "m/beta": [3],
            "top": [4]
        ])
        _ = try writeImage(romfs)

        let image = try GameDataArchive.open(at: output())
        XCTAssertEqual(image.entries.map { $0.name }, ["", "a", "m", "top", "z", "alpha", "beta", "zeta"])
        XCTAssertEqual(image.entries.map { $0.path }, ["", "a", "m", "top", "z", "a/alpha", "m/beta", "z/zeta"])
        XCTAssertEqual(image.entries[0].a, 1)
        XCTAssertEqual(image.entries[0].b, 4)
        XCTAssertEqual(image.entries[1].a, 5, "a's only child is alpha, at entry 5")
        XCTAssertEqual(image.entries[1].b, 1)
    }

    /// The identity line is what the host compares before mounting. It is recomputed
    /// here from upstream's description — FNV-1a 64 over the header and the whole
    /// index, as little-endian 64-bit words with the last one zero-padded — so this
    /// is an independent check of the code that writes it.
    func testTheIdentityLineMatchesTheFormatUpstreamDefines() throws {
        let romfs = try makeExtraction(["a.txt": Array("hello".utf8), "b/c.txt": Array("there".utf8)])
        let result = try writeImage(romfs)
        let bytes = try imageBytes()

        let indexOffset = Int(littleEndian64(bytes, 8))
        let indexSize = Int(littleEndian64(bytes, 16))
        let covered = Array(bytes[0..<32]) + Array(bytes[indexOffset..<(indexOffset + indexSize)])
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        var at = 0
        while at + 8 <= covered.count {
            var word: UInt64 = 0
            for index in 0..<8 { word |= UInt64(covered[at + index]) << (8 * UInt64(index)) }
            hash = (hash ^ word) &* 0x0000_0100_0000_01b3
            at += 8
        }
        if at < covered.count {
            var word: UInt64 = 0
            for index in 0..<(covered.count - at) {
                word |= UInt64(covered[at + index]) << (8 * UInt64(index))
            }
            hash = (hash ^ word) &* 0x0000_0100_0000_01b3
        }

        let expected = String(format: "DMROMFSID1 size=%lld index=%016llx", Int64(bytes.count), hash)
        XCTAssertEqual(result.identity, expected)
        XCTAssertEqual(try GameDataArchive.identityLine(of: GameDataArchive.imageURL(in: output())), expected)
        XCTAssertEqual(try GameDataArchive.loadManifest(at: output()).identity, expected)
    }

    func testTheImageIsVerifiedBeforeItIsPublished() throws {
        let romfs = try makeExtraction(["a.txt": Array("hello".utf8)])
        let result = try writeImage(romfs)
        XCTAssertEqual(try GameDataArchive.verify(at: output()), result.totalBytes)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: GameDataArchive.manifestURL(in: output()).path
        ))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: GameDataArchive.imageURL(in: output()).path
        ))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: GameDataArchive.imageURL(in: output()).path + GameDataArchive.partialSuffix
        ), "the half-written name must not survive publication")
    }

    /// A second run of the same extraction must not rewrite gigabytes: it re-checks
    /// the published image and says so.
    func testASecondRunOfTheSameExtractionRewritesNothing() throws {
        let romfs = try makeExtraction(["a.txt": Array("hello".utf8), "b.txt": Array("there".utf8)])
        _ = try writeImage(romfs)
        let before = try imageBytes()

        let second = try writeImage(romfs)
        XCTAssertTrue(second.alreadyComplete)
        XCTAssertEqual(second.verifiedBytes, second.totalBytes)
        XCTAssertEqual(try imageBytes(), before)
    }

    /// A different extraction identity is a different image, so the cache is not
    /// reused.
    func testADifferentExtractionInvalidatesTheImage() throws {
        let romfs = try makeExtraction(["a.txt": Array("hello".utf8)])
        _ = try writeImage(romfs)

        var changed = try published(romfs)
        changed.identity = "another-source"
        let second = try GameDataArchive.write(
            romFS: romfs, extraction: changed, output: output()
        )
        XCTAssertFalse(second.alreadyComplete, "a different source must not reuse the old image")
    }

    // MARK: - Refusals

    /// A file whose bytes no longer match the extraction manifest means the extracted
    /// folder is not the one that was verified, and nothing is published.
    func testAFileThatChangedSinceVerificationIsRefused() throws {
        let romfs = try makeExtraction(["a.txt": Array("hello".utf8)])
        let extraction = try published(romfs)
        try Data("HELLO".utf8).write(to: romfs.appendingPathComponent("files/a.txt"))

        XCTAssertThrowsError(
            try GameDataArchive.write(romFS: romfs, extraction: extraction, output: output())
        ) { error in
            guard case GameDataArchive.Error.sourceHashMismatch(let path, _, _) = error else {
                return XCTFail("expected sourceHashMismatch, got \(error)")
            }
            XCTAssertEqual(path, "a.txt")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output().path))
    }

    func testAFileThatIsMissingIsRefused() throws {
        let romfs = try makeExtraction(["a.txt": Array("hello".utf8)])
        let extraction = try published(romfs)
        try FileManager.default.removeItem(at: romfs.appendingPathComponent("files/a.txt"))

        XCTAssertThrowsError(
            try GameDataArchive.write(romFS: romfs, extraction: extraction, output: output())
        ) { error in
            guard case GameDataArchive.Error.sourceMissing(let path) = error else {
                return XCTFail("expected sourceMissing, got \(error)")
            }
            XCTAssertEqual(path, "a.txt")
        }
    }

    func testAPathThatCouldEscapeTheImageIsRefused() throws {
        let romfs = try makeExtraction(["a.txt": Array("hello".utf8)])
        var extraction = try published(romfs)
        extraction.files = [
            RomFSExtractor.File(path: "../escape.txt", bytes: 1, sha256: String(repeating: "0", count: 64))
        ]
        XCTAssertThrowsError(
            try GameDataArchive.write(romFS: romfs, extraction: extraction, output: output())
        ) { error in
            guard case GameDataArchive.Error.invalidPath(let path) = error else {
                return XCTFail("expected invalidPath, got \(error)")
            }
            XCTAssertEqual(path, "../escape.txt")
        }
    }

    func testAnExtractionWithNoFilesIsRefused() throws {
        let romfs = try makeExtraction([:])
        XCTAssertThrowsError(try writeImage(romfs)) { error in
            guard case GameDataArchive.Error.noFiles = error else {
                return XCTFail("expected noFiles, got \(error)")
            }
        }
    }

    func testAnEditedManifestIsRefused() throws {
        let romfs = try makeExtraction(["a.txt": Array("hello".utf8)])
        _ = try writeImage(romfs)

        let url = GameDataArchive.manifestURL(in: output())
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(text.contains("\"fileCount\""), "the manifest should name its file count")
        let edited = text.replacingOccurrences(of: "\"fileCount\":1", with: "\"fileCount\":2")
        XCTAssertNotEqual(edited, text, "the manifest should hold a file count of 1 to edit")
        try edited.write(to: url, atomically: true, encoding: .utf8)

        XCTAssertThrowsError(try GameDataArchive.loadManifest(at: output())) { error in
            guard case GameDataArchive.Error.archiveInvalid = error else {
                return XCTFail("expected archiveInvalid, got \(error)")
            }
        }
    }

    /// A copy cut off part way leaves the header pointing past the end of the file,
    /// which is the whole reason the index is last.
    func testATruncatedImageIsRefusedRatherThanMounted() throws {
        let romfs = try makeExtraction(["a.txt": Array("hello".utf8), "b.txt": Array("there".utf8)])
        _ = try writeImage(romfs)

        let url = GameDataArchive.imageURL(in: output())
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: 40)
        try handle.close()

        XCTAssertThrowsError(try GameDataArchive.open(at: output())) { error in
            guard case GameDataArchive.Error.imageTruncated = error else {
                return XCTFail("expected imageTruncated, got \(error)")
            }
        }
    }

    func testAMissingImageIsReported() throws {
        let romfs = try makeExtraction(["a.txt": Array("hello".utf8)])
        _ = try writeImage(romfs)
        try FileManager.default.removeItem(at: GameDataArchive.imageURL(in: output()))

        XCTAssertThrowsError(try GameDataArchive.verify(at: output())) { error in
            guard case GameDataArchive.Error.notAnImage = error else {
                return XCTFail("expected notAnImage, got \(error)")
            }
        }
    }

    /// A byte changed in the image's data must fail on the file that lives there.
    func testADamagedImageIsCaughtByTheFileThatLivesThere() throws {
        let romfs = try makeExtraction(["a.txt": Array("hello".utf8)])
        _ = try writeImage(romfs)

        let url = GameDataArchive.imageURL(in: output())
        let handle = try FileHandle(forUpdating: url)
        try handle.seek(toOffset: UInt64(GameDataArchive.headerSize))
        try handle.write(contentsOf: Data("J".utf8))
        try handle.close()

        XCTAssertThrowsError(try GameDataArchive.verify(at: output())) { error in
            guard case GameDataArchive.Error.verifyMismatch(let path, _, _) = error else {
                return XCTFail("expected verifyMismatch, got \(error)")
            }
            XCTAssertEqual(path, "a.txt")
        }
    }

    /// An index edited behind the archive's back no longer matches the manifest's own
    /// record of it. The byte changed is in the name pool, so the index still parses:
    /// the manifest's own hash of the index is what catches it.
    func testAnEditedIndexIsRefused() throws {
        let romfs = try makeExtraction(["a.txt": Array("hello".utf8), "b.txt": Array("there".utf8)])
        _ = try writeImage(romfs)

        let url = GameDataArchive.imageURL(in: output())
        let bytes = [UInt8](try Data(contentsOf: url))
        let handle = try FileHandle(forUpdating: url)
        try handle.seek(toOffset: UInt64(bytes.count - 1))
        try handle.write(contentsOf: Data([0x41]))
        try handle.close()

        XCTAssertThrowsError(try GameDataArchive.verify(at: output())) { error in
            guard case GameDataArchive.Error.archiveInvalid = error else {
                return XCTFail("expected archiveInvalid, got \(error)")
            }
        }
    }

    // MARK: - Cancellation and publication

    func testACancelledRunPublishesNothing() throws {
        let romfs = try makeExtraction(["a.txt": Array("hello".utf8), "b.txt": Array("there".utf8)])
        var asked = 0
        XCTAssertThrowsError(
            try writeImage(romfs, isCancelled: { asked += 1; return asked > 1 })
        ) { error in
            guard case GameDataArchive.Error.cancelled = error else {
                return XCTFail("expected cancelled, got \(error)")
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output().path))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: GameDataArchive.manifestURL(in: output()).path
        ))
    }

    /// A previous good image must survive a later run that fails.
    ///
    /// The published image alone is still valid, so the failure has to come from the
    /// source: the extracted folder lost a file the image was made from, which means
    /// the two no longer describe the same thing.
    func testAFailedRunKeepsTheImageThatWasAlreadyThere() throws {
        let romfs = try makeExtraction(["a.txt": Array("hello".utf8)])
        _ = try writeImage(romfs)
        let good = try imageBytes()

        try FileManager.default.removeItem(at: romfs.appendingPathComponent("files/a.txt"))
        XCTAssertThrowsError(try writeImage(romfs)) { error in
            guard case GameDataArchive.Error.sourceMissing(let path) = error else {
                return XCTFail("expected sourceMissing, got \(error)")
            }
            XCTAssertEqual(path, "a.txt")
        }
        XCTAssertEqual(try imageBytes(), good)
        XCTAssertEqual(try GameDataArchive.verify(at: output()), 5)
    }

    /// A file whose length did not change but whose bytes did is caught when it is
    /// copied, so a published image is never claimed to be an image of it.
    func testASameSizeChangeInTheSourceIsCaught() throws {
        let romfs = try makeExtraction(["a.txt": Array("hello".utf8)])
        _ = try writeImage(romfs)
        let good = try imageBytes()

        try Data("HELLO".utf8).write(to: romfs.appendingPathComponent("files/a.txt"))
        XCTAssertThrowsError(try writeImage(romfs)) { error in
            guard case GameDataArchive.Error.sourceHashMismatch(let path, _, _) = error else {
                return XCTFail("expected sourceHashMismatch, got \(error)")
            }
            XCTAssertEqual(path, "a.txt")
        }
        XCTAssertEqual(try imageBytes(), good)
    }

    // MARK: - Bounded memory

    /// The reader streams: a file is handed over in pieces no larger than the chunk
    /// size, so a multi-gigabyte file never has to fit in memory.
    func testTheReaderHandsOverPiecesNoLargerThanTheChunkSize() throws {
        let big = [UInt8](repeating: 0x7F, count: GameDataArchive.chunkSize * 2 + 123)
        let romfs = try makeExtraction(["big.bin": big])
        _ = try writeImage(romfs)

        let image = try GameDataArchive.open(at: output())
        let entry = try XCTUnwrap(image.entry("big.bin"))
        var pieces = 0
        var total = 0
        try image.stream(entry) { piece in
            XCTAssertLessThanOrEqual(piece.count, GameDataArchive.chunkSize)
            pieces += 1
            total += piece.count
        }
        XCTAssertEqual(total, big.count)
        XCTAssertEqual(pieces, 3)
    }

    // MARK: - Names the host will take

    /// Two files with one path cannot both be an entry of the same directory, and the
    /// host refuses an image whose child run is not strictly sorted.
    func testADuplicatePathIsRefusedBeforeAnythingIsWritten() throws {
        let romfs = try makeExtraction(["a.txt": Array("hello".utf8)])
        var extraction = try published(romfs)
        extraction.files = [extraction.files[0], extraction.files[0]]

        XCTAssertThrowsError(
            try GameDataArchive.write(romFS: romfs, extraction: extraction, output: output())
        ) { error in
            guard case GameDataArchive.Error.duplicatePath(let path) = error else {
                return XCTFail("expected duplicatePath, got \(error)")
            }
            XCTAssertEqual(path, "a.txt")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output().path))
    }

    /// A file and a directory cannot share a name either: the second path needs the
    /// first to be a directory, and the first says it is not. The conflict is the
    /// shared component, which is what the error names.
    func testAFileAndADirectoryWithOneNameAreRefused() throws {
        let romfs = try makeExtraction(["data": [1]])
        var extraction = try published(romfs)
        let file = extraction.files[0]
        extraction.files = [file, RomFSExtractor.File(path: "data/b.bin", bytes: 1, sha256: file.sha256)]

        XCTAssertThrowsError(
            try GameDataArchive.write(romFS: romfs, extraction: extraction, output: output())
        ) { error in
            guard case GameDataArchive.Error.duplicatePath(let path) = error else {
                return XCTFail("expected duplicatePath, got \(error)")
            }
            XCTAssertEqual(path, "data")
        }
    }

    /// The host's loader takes at most `maxNameLength` bytes in a name, so a longer one
    /// would make an image that never mounts.
    func testANameLongerThanTheHostAcceptsIsRefused() throws {
        let romfs = try makeExtraction(["a.txt": [1]])
        var extraction = try published(romfs)
        let long = String(repeating: "n", count: GameDataArchive.maxNameLength + 1)
        extraction.files = [
            RomFSExtractor.File(path: long, bytes: 1, sha256: String(repeating: "0", count: 64))
        ]

        XCTAssertThrowsError(
            try GameDataArchive.write(romFS: romfs, extraction: extraction, output: output())
        ) { error in
            guard case GameDataArchive.Error.invalidPath(let path) = error else {
                return XCTFail("expected invalidPath, got \(error)")
            }
            XCTAssertEqual(path, long)
        }
    }

    // MARK: - An index the host would refuse

    /// The host requires each directory's child run to start where the previous one
    /// ended. An index that says otherwise is refused here rather than mounted and then
    /// looked up wrongly.
    func testAChildRunThatDoesNotStartWhereTheLastEndedIsRefused() throws {
        let romfs = try makeExtraction(["a.txt": [1], "b.txt": [2]])
        _ = try writeImage(romfs)

        let url = GameDataArchive.imageURL(in: output())
        var bytes = [UInt8](try Data(contentsOf: url))
        let indexOffset = Int(littleEndian64(bytes, 8))
        // The root's first child, moved from entry 1 to entry 2.
        for offset in 0..<8 { bytes[indexOffset + offset] = offset == 0 ? 2 : 0 }
        try Data(bytes).write(to: url)

        XCTAssertThrowsError(try GameDataArchive.open(at: output())) { error in
            guard case GameDataArchive.Error.indexInvalid = error else {
                return XCTFail("expected indexInvalid, got \(error)")
            }
        }
    }

    /// A directory whose children are not in name order would make the binary search
    /// miss a path the image holds, so it is refused the way the host refuses it.
    func testChildrenOutOfOrderAreRefused() throws {
        let romfs = try makeExtraction(["a.txt": [1], "b.txt": [2]])
        _ = try writeImage(romfs)

        let url = GameDataArchive.imageURL(in: output())
        var bytes = [UInt8](try Data(contentsOf: url))
        let indexOffset = Int(littleEndian64(bytes, 8))
        // The two children's name offsets swapped: both names are five bytes long, so
        // the pool still reads as text, but the run now descends.
        let first = indexOffset + GameDataArchive.entrySize + 16
        let second = indexOffset + 2 * GameDataArchive.entrySize + 16
        let wasFirst = Array(bytes[first..<(first + 4)])
        let wasSecond = Array(bytes[second..<(second + 4)])
        bytes.replaceSubrange(first..<(first + 4), with: wasSecond)
        bytes.replaceSubrange(second..<(second + 4), with: wasFirst)
        try Data(bytes).write(to: url)

        XCTAssertThrowsError(try GameDataArchive.open(at: output())) { error in
            guard case GameDataArchive.Error.indexInvalid = error else {
                return XCTFail("expected indexInvalid, got \(error)")
            }
        }
    }

    /// The index must end at the end of the file; anything after it is not an image the
    /// host would mount.
    func testBytesAfterTheIndexAreRefused() throws {
        let romfs = try makeExtraction(["a.txt": [1]])
        _ = try writeImage(romfs)

        let url = GameDataArchive.imageURL(in: output())
        let handle = try FileHandle(forWritingTo: url)
        _ = try handle.seekToEnd()
        try handle.write(contentsOf: Data([0]))
        try handle.close()

        XCTAssertThrowsError(try GameDataArchive.open(at: output())) { error in
            guard case GameDataArchive.Error.imageTruncated = error else {
                return XCTFail("expected imageTruncated, got \(error)")
            }
        }
    }

    /// A manifest a caller built by hand is refused, not allowed to trap on a
    /// conversion to an unsigned type.
    func testAManifestWithNegativeNumbersIsRefused() throws {
        let romfs = try makeExtraction(["a.txt": [1]])
        _ = try writeImage(romfs)

        var manifest = try GameDataArchive.loadManifest(at: output())
        manifest.indexOffset = -1
        XCTAssertThrowsError(try GameDataArchive.verify(at: output(), manifest: manifest)) { error in
            guard case GameDataArchive.Error.archiveInvalid = error else {
                return XCTFail("expected archiveInvalid, got \(error)")
            }
        }
    }

    // MARK: - Helpers

    private func littleEndian64(_ bytes: [UInt8], _ at: Int) -> UInt64 {
        var value: UInt64 = 0
        for index in 0..<8 { value |= UInt64(bytes[at + index]) << (8 * UInt64(index)) }
        return value
    }

    private func littleEndian16(_ bytes: [UInt8], _ at: Int) -> UInt16 {
        UInt16(bytes[at]) | UInt16(bytes[at + 1]) << 8
    }
}
