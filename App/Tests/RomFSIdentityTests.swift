import XCTest
import Foundation

/// Tests for `romfs.id`, the identity file the host compares its game-data image
/// against, and for the app-bundle paths it sits beside.
///
/// **Why the identity is worth this many tests.** `dm/ios/Sources/main.m` treats a
/// missing `romfs.id` as `ROMFS_ID_NONE`, which it tolerates, and a *wrong* one as
/// `ROMFS_ID_DIFFERENT`, which fails the boot with a message. So writing the file is
/// only safe if it is right, and "right" means the `size` and `index` fields agree with
/// the image byte for byte — `romfs_id_same` compares those two alone.
///
/// The image here is built from the layout by hand, and the expected hash is computed
/// from `romfs_identity.h`'s description independently of `GameDataArchive`, so a
/// mistake shared by the writer and the hash would still be caught.
final class RomFSIdentityTests: XCTestCase {

    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("romfsidentity-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    // MARK: - A DMROMFS1 image built by hand

    /// The smallest image `GameDataArchive.identityLine` accepts: a 32-byte header, a
    /// 24-byte entry and a short name pool. Nothing here reads the entries, so the
    /// content only has to be shaped like an image.
    private func imageBytes(name: String = "hello.txt", data: [UInt8] = [1, 2, 3, 4]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: 32)
        out.replaceSubrange(0..<8, with: Array("DMROMFS1".utf8))
        let dataOffset = UInt64(out.count)
        out.append(contentsOf: data)
        while out.count % 16 != 0 { out.append(0) }
        let indexOffset = UInt64(out.count)
        let nameBytes = Array(name.utf8)

        var index: [UInt8] = []
        // Entry 0: the root, owning entry 1.
        append(&index, a: 1, b: 1, nameOffset: 0, nameLength: 0, type: 0)
        // Entry 1: the file.
        append(&index, a: dataOffset, b: UInt64(data.count), nameOffset: 0,
               nameLength: nameBytes.count, type: 1)
        index.append(contentsOf: nameBytes)
        out.append(contentsOf: index)

        put64(&out, 8, indexOffset)
        put64(&out, 16, UInt64(index.count))
        put64(&out, 24, 2)
        return out
    }

    private func writeImage(_ bytes: [UInt8], named name: String = "romfs.img") throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data(bytes).write(to: url)
        return url
    }

    private func append(
        _ index: inout [UInt8],
        a: UInt64,
        b: UInt64,
        nameOffset: Int,
        nameLength: Int,
        type: UInt8
    ) {
        for byte in 0..<8 { index.append(UInt8(truncatingIfNeeded: a >> (8 * UInt64(byte)))) }
        for byte in 0..<8 { index.append(UInt8(truncatingIfNeeded: b >> (8 * UInt64(byte)))) }
        for byte in 0..<4 { index.append(UInt8(truncatingIfNeeded: UInt32(nameOffset) >> (8 * UInt32(byte)))) }
        for byte in 0..<2 { index.append(UInt8(truncatingIfNeeded: UInt16(nameLength) >> (8 * UInt16(byte)))) }
        index.append(type)
        index.append(0)
    }

    private func put64(_ bytes: inout [UInt8], _ at: Int, _ value: UInt64) {
        for byte in 0..<8 { bytes[at + byte] = UInt8(truncatingIfNeeded: value >> (8 * UInt64(byte))) }
    }

    /// FNV-1a 64 over the header and the index as little-endian 64-bit words, the last
    /// one zero-padded — `romfs_identity.h`, computed here without touching
    /// `GameDataArchive`.
    private func expectedIndex(_ bytes: [UInt8]) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        func mix(_ word: UInt64) { hash = (hash ^ word) &* 0x0000_0100_0000_01b3 }
        func mixWords(_ slice: ArraySlice<UInt8>) {
            var at = slice.startIndex
            while at + 8 <= slice.endIndex {
                var word: UInt64 = 0
                for index in (0..<8).reversed() { word = (word << 8) | UInt64(slice[at + index]) }
                mix(word)
                at += 8
            }
            if at < slice.endIndex {
                var word: UInt64 = 0
                for index in (at..<slice.endIndex).reversed() {
                    word = (word << 8) | UInt64(slice[index])
                }
                mix(word)
            }
        }
        let indexOffset = bytes[8..<16].reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        mixWords(bytes[0..<32])
        mixWords(bytes[Int(indexOffset)...])
        return hash
    }

    // MARK: - Writing the identity

    func testTheIdentityNamesTheImageByItsSizeAndItsIndex() throws {
        let bytes = imageBytes()
        let url = try writeImage(bytes)
        let folder = directory.appendingPathComponent("App", isDirectory: true)

        let value = try RomFSIdentity.write(
            image: url, to: folder, title: "Test", version: "1.0.0", build: "70"
        )

        XCTAssertEqual(value.size, UInt64(bytes.count))
        XCTAssertEqual(value.index, expectedIndex(bytes))
        // The file has to be where the host looks for it, inside the bundle.
        let written = folder.appendingPathComponent("romfs.id")
        XCTAssertTrue(FileManager.default.fileExists(atPath: written.path))
        let text = try String(contentsOf: written, encoding: .utf8)
        XCTAssertTrue(text.hasPrefix("DMROMFSID1 "), "the line has to start with the magic: \(text)")
        XCTAssertTrue(text.hasSuffix("\n"), "the line ends with a newline, as romfs_id_text writes it")
    }

    func testTheIdentityRoundTripsThroughTheParser() throws {
        let bytes = imageBytes()
        let url = try writeImage(bytes)
        let folder = directory.appendingPathComponent("App", isDirectory: true)
        let value = try RomFSIdentity.write(
            image: url, to: folder, title: "Test", version: "1.0.0", build: "70"
        )

        let text = try String(contentsOf: folder.appendingPathComponent("romfs.id"), encoding: .utf8)
        let parsed = try RomFSIdentity.parse(text)

        XCTAssertTrue(RomFSIdentity.same(value, parsed))
        XCTAssertEqual(parsed.title, "Test")
        XCTAssertEqual(parsed.version, "1.0.0")
        XCTAssertEqual(parsed.build, "70")
        XCTAssertEqual(parsed.size, UInt64(bytes.count))
        XCTAssertEqual(parsed.index, expectedIndex(bytes))
    }

    func testAnImageWithADifferentIndexGetsADifferentHash() throws {
        // The point of the check: two images whose indexes differ must not compare equal,
        // or the host would mount the wrong one. The index is where a file's size and name
        // live, so an image holding more data has a different index. The two images are the
        // same total length, because the data region is padded to 16 bytes either way —
        // which is why the size alone would not tell them apart.
        let first = imageBytes(data: [1, 2, 3, 4])
        let second = imageBytes(data: [1, 2, 3, 4, 5])

        let a = try RomFSIdentity.value(ofImageAt: try writeImage(first, named: "a.img"),
                                        title: "T", version: "1", build: "1")
        let b = try RomFSIdentity.value(ofImageAt: try writeImage(second, named: "b.img"),
                                        title: "T", version: "1", build: "1")

        XCTAssertEqual(a.size, b.size, "the fixtures are only interesting if the sizes match")
        XCTAssertNotEqual(a.index, b.index, "the index records the file's size, so it differs")
        XCTAssertFalse(RomFSIdentity.same(a, b))
    }

    func testTheHashCoversTheHeaderAndTheIndexAndNotTheFileData() throws {
        // This is a property of the format, not of this project, and it is worth pinning
        // because it is easy to assume otherwise: `romfs_id_index` hashes the 32-byte
        // header and the index, and never reads the file data. So it is a cheap identity
        // for deciding whether an image is the one the build made — not a checksum, and
        // it cannot detect damage inside a file's contents. The integrity of the data is
        // IVFC's job, at extraction time, where every block is hashed.
        let first = imageBytes(data: [1, 2, 3, 4])
        let second = imageBytes(data: [9, 9, 9, 9])
        XCTAssertEqual(first.count, second.count, "the two images differ only in the data")

        let a = try RomFSIdentity.value(ofImageAt: try writeImage(first, named: "a.img"),
                                        title: "T", version: "1", build: "1")
        let b = try RomFSIdentity.value(ofImageAt: try writeImage(second, named: "b.img"),
                                        title: "T", version: "1", build: "1")

        XCTAssertEqual(a.index, b.index, "the data is not part of the hash")
        XCTAssertEqual(a.size, b.size)
        XCTAssertTrue(RomFSIdentity.same(a, b), "which is why the identity is a match check, not a checksum")
    }

    func testTheDescriptiveFieldsAreNotPartOfTheComparison() throws {
        // `romfs_id_same` compares size and index alone, so a rebuild that only changes
        // the version string still matches the image it was built from.
        let a = RomFSIdentity.Value(title: "A", version: "1.0", build: "1", size: 100, index: 7)
        let b = RomFSIdentity.Value(title: "B", version: "2.0", build: "2", size: 100, index: 7)

        XCTAssertTrue(RomFSIdentity.same(a, b))
        XCTAssertFalse(RomFSIdentity.same(a, RomFSIdentity.Value(
            title: "A", version: "1.0", build: "1", size: 101, index: 7
        )))
        XCTAssertFalse(RomFSIdentity.same(a, RomFSIdentity.Value(
            title: "A", version: "1.0", build: "1", size: 100, index: 8
        )))
    }

    func testTheLineUsesTheShapeTheHostParses() throws {
        let value = RomFSIdentity.Value(title: "T", version: "1.0.0", build: "70", size: 1234, index: 0xABCD)
        let text = value.text

        XCTAssertEqual(text, "DMROMFSID1 title=T version=1.0.0 build=70 size=1234 index=000000000000abcd")
        // Six tokens: the magic and five `name=value` fields.
        XCTAssertEqual(text.split(separator: " ").count, 6)
    }

    func testADescriptiveFieldWithASpaceOrAnEqualsIsMadeSafe() throws {
        // A space would split the field and an `=` would split the key, and either one
        // would make the host read a different line from the one that was written.
        let value = RomFSIdentity.Value(
            title: "The King is Watching", version: "1.0=0", build: "b 70", size: 1, index: 2
        )
        let text = value.text

        XCTAssertEqual(text.split(separator: " ").count, 6, "a space in a field must not add a token")
        let parsed = try RomFSIdentity.parse(text)
        XCTAssertEqual(parsed.size, 1)
        XCTAssertEqual(parsed.index, 2)
        XCTAssertEqual(parsed.title, "The_King_is_Watching")
    }

    func testAnEmptyDescriptiveFieldBecomesADash() {
        XCTAssertEqual(RomFSIdentity.Value.clean(""), "-")
        XCTAssertEqual(RomFSIdentity.Value.clean("a b"), "a_b")
        XCTAssertEqual(RomFSIdentity.Value.clean("1.0.0-x+b"), "1.0.0-x+b")
        XCTAssertEqual(RomFSIdentity.Value.clean("é"), "_")
    }

    // MARK: - Reading an identity

    func testTheParserRequiresTheMagic() {
        XCTAssertThrowsError(try RomFSIdentity.parse("DMROMFSID2 size=1 index=2")) { error in
            guard case RomFSIdentity.Error.notAnIdentity = error else {
                return XCTFail("expected notAnIdentity, got \(error)")
            }
        }
    }

    func testTheParserRequiresASizeAndAnIndex() {
        // Those are the two fields that decide a match; without them the line says nothing
        // the host could compare, so it is refused rather than read as zeros.
        for line in ["DMROMFSID1 title=T version=1 build=1", "DMROMFSID1 size=1", "DMROMFSID1 index=2"] {
            XCTAssertThrowsError(try RomFSIdentity.parse(line), "\(line) should be refused") { error in
                guard case RomFSIdentity.Error.notAnIdentity = error else {
                    return XCTFail("expected notAnIdentity for \(line), got \(error)")
                }
            }
        }
    }

    func testTheParserIgnoresAKeyItDoesNotKnow() throws {
        // The host walks tokens and only looks at the six names it knows.
        let value = try RomFSIdentity.parse("DMROMFSID1 size=10 index=ff something=else title=T")

        XCTAssertEqual(value.size, 10)
        XCTAssertEqual(value.index, 0xFF)
        XCTAssertEqual(value.title, "T")
    }

    func testTheParserRefusesASizeOrAnIndexThatIsNotANumber() {
        XCTAssertThrowsError(try RomFSIdentity.parse("DMROMFSID1 size=ten index=1"))
        XCTAssertThrowsError(try RomFSIdentity.parse("DMROMFSID1 size=1 index=zz"))
        // A 17-digit index does not fit the host's field.
        XCTAssertThrowsError(try RomFSIdentity.parse("DMROMFSID1 size=1 index=00000000000000001"))
    }

    func testTheParserReadsTheIndexAsHex() throws {
        let value = try RomFSIdentity.parse("DMROMFSID1 size=0 index=deadbeefdeadbeef")

        XCTAssertEqual(value.index, 0xDEAD_BEEF_DEAD_BEEF)
        XCTAssertEqual(value.size, 0)
    }

    func testTheParserTakesTheFirstLine() throws {
        let value = try RomFSIdentity.parse("DMROMFSID1 size=1 index=2\nDMROMFSID1 size=3 index=4\n")

        XCTAssertEqual(value.size, 1)
        XCTAssertEqual(value.index, 2)
    }

    // MARK: - Refusals

    func testAnImageWithTheWrongMagicIsNotIdentified() throws {
        var bytes = imageBytes()
        bytes.replaceSubrange(0..<8, with: Array("DMROMFS2".utf8))
        let url = try writeImage(bytes)

        XCTAssertThrowsError(try RomFSIdentity.value(ofImageAt: url, title: "T", version: "1", build: "1")) {
            error in
            guard case RomFSIdentity.Error.imageUnusable = error else {
                return XCTFail("expected imageUnusable, got \(error)")
            }
        }
    }

    func testAnImageWhoseIndexDoesNotEndAtTheEndOfTheFileIsNotIdentified() throws {
        var bytes = imageBytes()
        bytes.append(contentsOf: [0, 0, 0, 0])
        let url = try writeImage(bytes)

        XCTAssertThrowsError(try RomFSIdentity.value(ofImageAt: url, title: "T", version: "1", build: "1")) {
            error in
            guard case RomFSIdentity.Error.imageUnusable = error else {
                return XCTFail("expected imageUnusable, got \(error)")
            }
        }
    }

    func testAnImageThatIsNotOnDiskIsNotIdentified() {
        let missing = directory.appendingPathComponent("absent.img")

        XCTAssertThrowsError(try RomFSIdentity.value(ofImageAt: missing, title: "T", version: "1", build: "1")) {
            error in
            guard case RomFSIdentity.Error.imageUnusable = error else {
                return XCTFail("expected imageUnusable, got \(error)")
            }
        }
    }

    func testWritingTheIdentityLeavesNoTemporaryFile() throws {
        let url = try writeImage(imageBytes())
        let folder = directory.appendingPathComponent("App", isDirectory: true)

        try RomFSIdentity.write(image: url, to: folder, title: "T", version: "1", build: "1")

        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        XCTAssertEqual(names, ["romfs.id"])
    }

    // MARK: - The host's paths

    func testTheHostFindsTheImageAndTheIdentityWhereItLooks() {
        // Both names come from the host's own source: `main.m` passes
        // `<bundle>/romfs.id` and `Documents/romfs.img`. The lookup is
        // case-insensitive, so the image this project writes, `RomFS.img`, is found too —
        // but only directly in Documents, never in the `GameData/` subfolder it used to go
        // to, which is the mistake the audit found.
        XCTAssertEqual(RomFSIdentity.hostImageName, "romfs.img")
        XCTAssertEqual(RomFSIdentity.hostIdentityName, "romfs.id")
        XCTAssertEqual(RomFSIdentity.magic, "DMROMFSID1")
        XCTAssertEqual(GameDataArchive.imageName, "RomFS.img")
        // Same name in any letter case, and `romfs_document_images` compares that way.
        XCTAssertEqual(RomFSIdentity.hostImageName.lowercased(), GameDataArchive.imageName.lowercased())
    }

    func testTheAppBundlePathsAreTheOnesTheHostReads() {
        XCTAssertEqual(HostBundle.shaderFolder, "msl")
        XCTAssertEqual(HostBundle.hostFolder, "dm")
        XCTAssertEqual(HostBundle.pipelineArchive, "pso")
        XCTAssertEqual(HostBundle.addOnFolder, "aoc")
        XCTAssertEqual(HostBundle.payloadFolder, "Payload")
        XCTAssertEqual(HostBundle.shaderLibraryPath(chain: "0123456789ab"), "msl/b-0123456789ab.img")
        XCTAssertEqual(HostBundle.shaderFolderPath(program: nil), "msl")
        XCTAssertEqual(HostBundle.shaderFolderPath(program: ""), "msl")
        XCTAssertEqual(HostBundle.shaderFolderPath(program: "p1"), "msl/p1")
        XCTAssertEqual(HostBundle.archiveName(app: "Game", path: "dm/tables.bin"),
                       "Payload/Game.app/dm/tables.bin")
    }

    func testTheShaderTableGoesWhereTheHostLoadsItFrom() {
        // `main.m` sets DM_NVN_SHMAP from `<App>/dm/shader_map.tsv` (or `<App>/dm/p<N>/`),
        // so packing the libraries without the table gives the host a path to nothing.
        XCTAssertEqual(HostBundle.shaderMapName, "shader_map.tsv")
        XCTAssertEqual(HostBundle.shaderMapPath(), "dm/shader_map.tsv")
        XCTAssertEqual(HostBundle.shaderMapPath(program: nil), "dm/shader_map.tsv")
        XCTAssertEqual(HostBundle.shaderMapPath(program: "p2"), "dm/p2/shader_map.tsv")
        XCTAssertEqual(HostBundle.hostFolderPath(program: nil), "dm")
        XCTAssertEqual(HostBundle.hostFolderPath(program: "p2"), "dm/p2")
    }

    func testAPlacementThatClimbsOutOfTheBundleIsRefused() throws {
        let file = directory.appendingPathComponent("file")
        try Data([1]).write(to: file)

        for path in ["../escape", "/absolute", "", "a//b", "./a", "a/../b", "a/"] {
            let placement = HostBundle.Placement(source: file, path: path)
            XCTAssertThrowsError(try HostBundle.validate([placement]), "\(path) should be refused") { error in
                guard case HostBundle.Error.invalidPath = error else {
                    return XCTFail("expected invalidPath for \"\(path)\", got \(error)")
                }
            }
        }
    }

    func testTwoPlacementsAtOnePathAreRefused() throws {
        let file = directory.appendingPathComponent("file")
        try Data([1]).write(to: file)
        let placements = [
            HostBundle.Placement(source: file, path: "dm/a.bin"),
            HostBundle.Placement(source: file, path: "dm/a.bin")
        ]

        XCTAssertThrowsError(try HostBundle.validate(placements)) { error in
            guard case HostBundle.Error.collision(let path) = error else {
                return XCTFail("expected collision, got \(error)")
            }
            XCTAssertEqual(path, "dm/a.bin")
        }
    }

    func testAPlacementWhoseFileIsMissingIsRefused() {
        let missing = directory.appendingPathComponent("absent.bin")
        let placements = [HostBundle.Placement(source: missing, path: "dm/absent.bin")]

        XCTAssertThrowsError(try HostBundle.validate(placements)) { error in
            guard case HostBundle.Error.missing(let path) = error else {
                return XCTFail("expected missing, got \(error)")
            }
            XCTAssertEqual(path, "dm/absent.bin")
        }
    }
}
