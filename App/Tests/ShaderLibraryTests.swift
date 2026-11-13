import XCTest
import Foundation

/// Tests for the shader library image: the `b-<chain>.img` file the host mounts and reads
/// in place through `msl_image.h`.
///
/// The image is the `DMROMFS1` layout — upstream's, shared with the game-data image — with
/// one flat folder of `<key>_b.metallib` and `<key>_b.json` files, each file's data aligned
/// to 16 bytes because Metal is handed a pointer into the mapped file.
///
/// **Two independent checks, and neither is a round trip through the writer alone.** The
/// bytes are built here from the layout, so the reader is tested against the format rather
/// than against its sibling; and an image the writer produced is handed to `HostImage`,
/// the transcription of the host's `romfs_image_open` in `HostImageCompatibilityTests`,
/// which shares no code with `ShaderLibrary`. A writer and a reader built from the same
/// one-page description can agree with each other and both be wrong, which is what the
/// NCA counter bug was; the host's own rules are the only check that could catch it.
///
/// Nothing here needs a game, a key or a device.
final class ShaderLibraryTests: XCTestCase {

    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("shaderlibrary-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    // MARK: - Fixtures

    private func output() -> URL {
        directory.appendingPathComponent("b-1.img")
    }

    /// A library file's bytes. The library name decides nothing about the content, so the
    /// bytes are derived from the key to make a mismatch visible.
    private func bytes(for key: String, count: Int) -> [UInt8] {
        let seed = UInt8(key.suffix(2), radix: 16) ?? 0
        return (0..<count).map { UInt8(truncatingIfNeeded: Int(seed) &+ $0 &* 3) }
    }

    /// A pair of files for one shader key, as `shader_lib.py` packs them.
    private func shader(_ key: String, libraryBytes: Int = 300, reflectionBytes: Int = 40)
        -> [ShaderLibrary.File]
    {
        [
            ShaderLibrary.File(
                name: ShaderLibrary.libraryName(for: key),
                bytes: bytes(for: key, count: libraryBytes)
            ),
            ShaderLibrary.File(
                name: ShaderLibrary.reflectionName(for: key),
                bytes: bytes(for: key, count: reflectionBytes)
            )
        ]
    }

    // MARK: - An image built from the layout, without the writer

    /// Packs a `DMROMFS1` image from an explicit entry list.
    ///
    /// The entry table's fields are stated rather than derived: `a` and `b` are a file's
    /// offset and size, or a directory's first child and child count. That is what lets a
    /// test describe an image the writer would refuse to produce.
    private struct HandBuilt {

        struct Entry {
            var name: [UInt8]
            var isDirectory: Bool
            /// A file's data, or nothing for a directory.
            var bytes: [UInt8]
            /// A directory's first child and child count. Derived for a file.
            var firstChild: UInt64
            var childCount: UInt64
            var flags: UInt8

            static func root(childCount: UInt64) -> Entry {
                Entry(name: [], isDirectory: true, bytes: [], firstChild: 1,
                      childCount: childCount, flags: 0)
            }

            static func file(_ name: String, _ bytes: [UInt8], flags: UInt8 = 0) -> Entry {
                Entry(name: Array(name.utf8), isDirectory: false, bytes: bytes,
                      firstChild: 0, childCount: 0, flags: flags)
            }

            static func directory(_ name: String, firstChild: UInt64, count: UInt64) -> Entry {
                Entry(name: Array(name.utf8), isDirectory: true, bytes: [],
                      firstChild: firstChild, childCount: count, flags: 0)
            }
        }

        /// The image's bytes, with each file's data aligned to `alignment`.
        static func bytes(_ entries: [Entry], alignment: UInt64 = 16) -> [UInt8] {
            var out = [UInt8](repeating: 0, count: 32)
            out.replaceSubrange(0..<8, with: Array("DMROMFS1".utf8))

            var offsets: [UInt64] = []
            for entry in entries {
                guard !entry.isDirectory else { offsets.append(0); continue }
                let aligned = (UInt64(out.count) + alignment - 1) / alignment * alignment
                if aligned > UInt64(out.count) {
                    out.append(contentsOf: [UInt8](repeating: 0, count: Int(aligned) - out.count))
                }
                offsets.append(UInt64(out.count))
                out.append(contentsOf: entry.bytes)
            }

            let indexOffset = UInt64(out.count)
            var index: [UInt8] = []
            var pool: [UInt8] = []
            for (position, entry) in entries.enumerated() {
                let a = entry.isDirectory ? entry.firstChild : offsets[position]
                let b = entry.isDirectory ? entry.childCount : UInt64(entry.bytes.count)
                append(&index, a: a, b: b, nameOffset: pool.count,
                       nameLength: entry.name.count, type: entry.isDirectory ? 0 : 1,
                       flags: entry.flags)
                pool.append(contentsOf: entry.name)
            }
            out.append(contentsOf: index)
            out.append(contentsOf: pool)

            put64(&out, 8, indexOffset)
            put64(&out, 16, UInt64(index.count + pool.count))
            put64(&out, 24, UInt64(entries.count))
            return out
        }

        private static func append(
            _ index: inout [UInt8],
            a: UInt64,
            b: UInt64,
            nameOffset: Int,
            nameLength: Int,
            type: UInt8,
            flags: UInt8
        ) {
            for byte in 0..<8 { index.append(UInt8(truncatingIfNeeded: a >> (8 * UInt64(byte)))) }
            for byte in 0..<8 { index.append(UInt8(truncatingIfNeeded: b >> (8 * UInt64(byte)))) }
            let offset = UInt32(truncatingIfNeeded: nameOffset)
            for byte in 0..<4 { index.append(UInt8(truncatingIfNeeded: offset >> (8 * UInt64(byte)))) }
            let length = UInt16(truncatingIfNeeded: nameLength)
            for byte in 0..<2 { index.append(UInt8(truncatingIfNeeded: length >> (8 * UInt64(byte)))) }
            index.append(type)
            index.append(flags)
        }

        private static func put64(_ bytes: inout [UInt8], _ at: Int, _ value: UInt64) {
            for byte in 0..<8 { bytes[at + byte] = UInt8(truncatingIfNeeded: value >> (8 * UInt64(byte))) }
        }
    }

    private func write(_ bytes: [UInt8], named name: String) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data(bytes).write(to: url)
        return url
    }

    private func u32(_ bytes: [UInt8], _ at: Int) -> UInt32 {
        UInt32(bytes[at]) | UInt32(bytes[at + 1]) << 8 | UInt32(bytes[at + 2]) << 16
            | UInt32(bytes[at + 3]) << 24
    }

    private func u64(_ bytes: [UInt8], _ at: Int) -> UInt64 {
        var value: UInt64 = 0
        for index in (0..<8).reversed() { value = (value << 8) | UInt64(bytes[at + index]) }
        return value
    }

    // MARK: - Writing an image

    func testEveryFileSurvivesTheRoundTripWithItsBytesIntact() throws {
        let files = shader("0011223344556677") + shader("8899aabbccddeeff", libraryBytes: 512)
        let result = try ShaderLibrary.write(files: files, chain: "1", output: output())

        XCTAssertEqual(result.fileCount, 4)
        let read = try ShaderLibrary.read(at: output())
        XCTAssertEqual(read.count, 4)
        for file in files {
            let found = read.first { $0.name == file.name }
            XCTAssertNotNil(found, "\(file.name) is missing from the image")
            XCTAssertEqual(found?.bytes, file.bytes, "\(file.name) did not come back byte for byte")
        }
        // The read-back inside `write` reports what it verified, so a build can say how
        // much of the library was proven rather than that it "succeeded".
        XCTAssertEqual(result.verifiedBytes, Int64(files.reduce(0) { $0 + $1.bytes.count }))
    }

    func testTheImageIsUpstreamsDmromfs1WithItsIndexLast() throws {
        let files = shader("0000000000000001")
        _ = try ShaderLibrary.write(files: files, chain: "2", output: output())
        let bytes = [UInt8](try Data(contentsOf: output()))

        XCTAssertEqual(Array(bytes[0..<8]), Array("DMROMFS1".utf8))
        let indexOffset = u64(bytes, 8)
        let indexSize = u64(bytes, 16)
        let count = u64(bytes, 24)

        XCTAssertEqual(count, UInt64(files.count + 1), "one root entry plus one per file")
        XCTAssertEqual(indexOffset + indexSize, UInt64(bytes.count), "the index ends at the end of the file")
        XCTAssertGreaterThanOrEqual(indexOffset, 32)
        XCTAssertEqual(indexSize, UInt64(files.count + 1) * 24 + UInt64(files.reduce(0) { $0 + $1.name.utf8.count }))
    }

    func testEveryFilesDataIsAlignedToSixteenBytes() throws {
        // Metal is handed a pointer into the mapped image, so a file's first byte has to
        // sit where the file's page begins: `shader_lib.py`'s ALIGN = 16.
        let files = [
            ShaderLibrary.File(name: "a_b.metallib", bytes: [UInt8](repeating: 1, count: 37)),
            ShaderLibrary.File(name: "b_b.metallib", bytes: [UInt8](repeating: 2, count: 1)),
            ShaderLibrary.File(name: "c_b.metallib", bytes: [UInt8](repeating: 3, count: 64))
        ]
        _ = try ShaderLibrary.write(files: files, chain: "3", output: output())
        let bytes = [UInt8](try Data(contentsOf: output()))
        let indexOffset = Int(u64(bytes, 8))

        // The index is `[root, a, b, c]` in name order, 24 bytes each.
        let entries = (0..<4).map { position -> (a: UInt64, b: UInt64) in
            let at = indexOffset + position * 24
            return (u64(bytes, at), u64(bytes, at + 8))
        }
        XCTAssertEqual(entries[0].b, 3, "the root owns the three files")
        for entry in entries.dropFirst() {
            XCTAssertEqual(entry.a % 16, 0, "a file's data starts at \(entry.a), which is not a multiple of 16")
        }
        XCTAssertEqual(entries[1].b, 37)
        XCTAssertEqual(entries[2].b, 1)
        XCTAssertEqual(entries[3].b, 64)
    }

    func testTheFilesAreStoredInNameOrderWhateverOrderTheyAreGiven() throws {
        // The host's loader requires each directory's children in name order and refuses
        // an image that breaks it, so the order is decided by the writer rather than by
        // whichever order the translator happened to finish in.
        let files = [
            ShaderLibrary.File(name: "ffff000000000000_b.metallib", bytes: [9]),
            ShaderLibrary.File(name: "0000000000000001_b.metallib", bytes: [1]),
            ShaderLibrary.File(name: "8888888888888888_b.metallib", bytes: [8])
        ]
        _ = try ShaderLibrary.write(files: files, chain: "4", output: output())
        let read = try ShaderLibrary.read(at: output())

        XCTAssertEqual(read.map { $0.name }, [
            "0000000000000001_b.metallib",
            "8888888888888888_b.metallib",
            "ffff000000000000_b.metallib"
        ])
    }

    func testTheWrittenImagePassesTheHostsOwnLoader() throws {
        // The one check that could catch a rule both this project's writer and its reader
        // got wrong: `HostImage` is a transcription of `romfs_image_open` and shares no
        // code with either.
        let files = shader("1111222233334444") + shader("5555666677778888", libraryBytes: 128)
        _ = try ShaderLibrary.write(files: files, chain: "5", output: output())
        let bytes = [UInt8](try Data(contentsOf: output()))

        let image = try HostImage(bytes: bytes)

        XCTAssertEqual(image.entries.count, files.count + 1)
        XCTAssertEqual(image.damaged, 0, "a shader library carries no damaged-file flags")
        for file in files {
            let entry = try XCTUnwrap(
                image.entry(file.name), "the host's loader does not find \(file.name)"
            )
            XCTAssertEqual(entry.b, UInt64(file.bytes.count))
            let start = Int(entry.a)
            XCTAssertEqual(Array(bytes[start..<(start + file.bytes.count)]), file.bytes)
        }
    }

    func testAnImageWithOneFileIsStillAValidImage() throws {
        let files = [ShaderLibrary.File(name: "abcdef0123456789_b.metallib", bytes: [7, 7, 7])]
        _ = try ShaderLibrary.write(files: files, chain: "6", output: output())

        let read = try ShaderLibrary.read(at: output())

        XCTAssertEqual(read.count, 1)
        XCTAssertEqual(read.first?.bytes, [7, 7, 7])
    }

    func testTheImageIsWrittenToAPartFileAndPublishedByRename() throws {
        // A run that stops part-way must not leave a file the host would mount as a
        // finished library, so the image is built under another name and renamed.
        let files = shader("aaaabbbbccccdddd")
        _ = try ShaderLibrary.write(files: files, chain: "7", output: output())

        XCTAssertTrue(FileManager.default.fileExists(atPath: output().path))
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: output().path + ".part"),
            "the part file was left behind"
        )
    }

    func testCancellingLeavesNoImageBehind() throws {
        let files = shader("1212121212121212")
        var calls = 0

        XCTAssertThrowsError(try ShaderLibrary.write(
            files: files,
            chain: "8",
            output: output(),
            isCancelled: { calls += 1; return calls > 1 }
        )) { error in
            guard case ShaderLibrary.Error.cancelled = error else {
                return XCTFail("expected cancelled, got \(error)")
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output().path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: output().path + ".part"))
    }

    // MARK: - Refusals before writing

    func testALibraryWithNoFilesIsRefused() {
        XCTAssertThrowsError(try ShaderLibrary.write(files: [], chain: "1", output: output())) { error in
            guard case ShaderLibrary.Error.noFiles = error else {
                return XCTFail("expected noFiles, got \(error)")
            }
        }
    }

    func testTheSameNameTwiceIsRefused() {
        // Two files with one name make one of them unreachable, and the host's lookup
        // would find whichever the binary search landed on.
        let files = [
            ShaderLibrary.File(name: "9999999999999999_b.metallib", bytes: [1]),
            ShaderLibrary.File(name: "9999999999999999_b.metallib", bytes: [2])
        ]

        XCTAssertThrowsError(try ShaderLibrary.write(files: files, chain: "1", output: output())) { error in
            guard case ShaderLibrary.Error.duplicateName(let name) = error else {
                return XCTFail("expected duplicateName, got \(error)")
            }
            XCTAssertEqual(name, "9999999999999999_b.metallib")
        }
    }

    func testANameTheHostsLoaderWouldRefuseIsRefused() {
        for name in ["", "a/b.metallib", ".", "..", String(repeating: "x", count: 0x301)] {
            let files = [ShaderLibrary.File(name: name, bytes: [1])]
            XCTAssertThrowsError(try ShaderLibrary.write(files: files, chain: "1", output: output()),
                                  "\"\(name)\" should be refused") { error in
                guard case ShaderLibrary.Error.invalidName = error else {
                    return XCTFail("expected invalidName for \"\(name)\", got \(error)")
                }
            }
        }
    }

    func testANameOfExactlyTheHostsLimitIsAccepted() {
        // The host refuses `nlen > 0x300`, so 0x300 itself is allowed. Refusing it here
        // would reject a library the host would mount.
        let name = String(repeating: "x", count: 0x300)
        XCTAssertNoThrow(try ShaderLibrary.check(name: name))
        XCTAssertThrowsError(try ShaderLibrary.check(name: name + "x"))
    }

    // MARK: - Reading an image built from the layout

    func testAnImageBuiltFromTheLayoutIsRead() throws {
        let one: [UInt8] = [0xDE, 0xAD, 0xBE, 0xEF, 0x01, 0x02]
        let two: [UInt8] = [0x11, 0x22, 0x33]
        let url = try write(HandBuilt.bytes([
            .root(childCount: 2),
            .file("aaaa000011112222_b.metallib", one),
            .file("bbbb333344445555_b.json", two)
        ]), named: "handbuilt.img")

        let read = try ShaderLibrary.read(at: url)

        XCTAssertEqual(read.map { $0.name }, ["aaaa000011112222_b.metallib", "bbbb333344445555_b.json"])
        XCTAssertEqual(read.first?.bytes, one)
        XCTAssertEqual(read.last?.bytes, two)
    }

    func testAnImageWhoseIndexDoesNotEndAtTheEndOfTheFileIsRefused() throws {
        var bytes = HandBuilt.bytes([
            .root(childCount: 1),
            .file("cccc_b.metallib", [1, 2, 3])
        ])
        bytes.append(contentsOf: [0, 0, 0, 0])          // trailing junk after the index
        let url = try write(bytes, named: "trailing.img")

        XCTAssertThrowsError(try ShaderLibrary.read(at: url)) { error in
            guard case ShaderLibrary.Error.imageTruncated = error else {
                return XCTFail("expected imageTruncated, got \(error)")
            }
        }
    }

    func testAnImageWithTheWrongMagicIsRefused() throws {
        var bytes = HandBuilt.bytes([
            .root(childCount: 1),
            .file("dddd_b.metallib", [1])
        ])
        bytes.replaceSubrange(0..<8, with: Array("DMROMFS2".utf8))
        let url = try write(bytes, named: "magic.img")

        XCTAssertThrowsError(try ShaderLibrary.read(at: url)) { error in
            guard case ShaderLibrary.Error.notAnImage = error else {
                return XCTFail("expected notAnImage, got \(error)")
            }
        }
    }

    func testAFileShorterThanTheHeaderIsNotAnImage() throws {
        let url = try write([UInt8](repeating: 0, count: 8), named: "short.img")

        XCTAssertThrowsError(try ShaderLibrary.read(at: url)) { error in
            guard case ShaderLibrary.Error.notAnImage = error else {
                return XCTFail("expected notAnImage, got \(error)")
            }
        }
    }

    func testAnImageWithNoFileBehindItIsReported() {
        let missing = directory.appendingPathComponent("absent.img")

        XCTAssertThrowsError(try ShaderLibrary.read(at: missing)) { error in
            guard case ShaderLibrary.Error.notAnImage = error else {
                return XCTFail("expected notAnImage, got \(error)")
            }
        }
    }

    func testARootThatIsNotANamelessDirectoryIsRefused() throws {
        // The host checks `if (m->e[0].type || m->e[0].nlen) goto bad`.
        let url = try write(HandBuilt.bytes([
            .file("rootname", []),
            .file("eeee_b.metallib", [1])
        ]), named: "rootnamed.img")

        XCTAssertThrowsError(try ShaderLibrary.read(at: url)) { error in
            guard case ShaderLibrary.Error.indexInvalid = error else {
                return XCTFail("expected indexInvalid, got \(error)")
            }
        }
    }

    func testChildrenOutOfNameOrderAreRefused() throws {
        // The host's loader binary-searches each directory's run, so an unsorted run is
        // not a cosmetic problem: a name that is present would not be found.
        let url = try write(HandBuilt.bytes([
            .root(childCount: 2),
            .file("zzzz_b.metallib", [1]),
            .file("aaaa_b.metallib", [2])
        ]), named: "unsorted.img")

        XCTAssertThrowsError(try ShaderLibrary.read(at: url)) { error in
            guard case ShaderLibrary.Error.indexInvalid(let why) = error else {
                return XCTFail("expected indexInvalid, got \(error)")
            }
            XCTAssertTrue(why.contains("name order"), "the message has to say what is wrong: \(why)")
        }
    }

    func testAFileNameCarryingASlashIsRefused() throws {
        let url = try write(HandBuilt.bytes([
            .root(childCount: 1),
            .file("dir/ffff_b.metallib", [1])
        ]), named: "slash.img")

        XCTAssertThrowsError(try ShaderLibrary.read(at: url)) { error in
            guard case ShaderLibrary.Error.invalidName = error else {
                return XCTFail("expected invalidName, got \(error)")
            }
        }
    }

    func testAFileNameLongerThanTheHostsLimitIsRefused() throws {
        let url = try write(HandBuilt.bytes([
            .root(childCount: 1),
            .file(String(repeating: "y", count: 0x301), [1])
        ]), named: "longname.img")

        XCTAssertThrowsError(try ShaderLibrary.read(at: url)) { error in
            guard case ShaderLibrary.Error.invalidName = error else {
                return XCTFail("expected invalidName, got \(error)")
            }
        }
    }

    func testAFileWhoseDataRunsPastTheIndexIsRefused() throws {
        var bytes = HandBuilt.bytes([
            .root(childCount: 1),
            .file("1111_b.metallib", [1, 2, 3, 4])
        ])
        // The single file's size, in its index entry's `b` field, is grown past the index.
        let indexOffset = Int(u64(bytes, 8))
        let sizeAt = indexOffset + 24 + 8
        let grown = u64(bytes, sizeAt) + 4096
        for byte in 0..<8 { bytes[sizeAt + byte] = UInt8(truncatingIfNeeded: grown >> (8 * UInt64(byte))) }
        let url = try write(bytes, named: "oversized.img")

        XCTAssertThrowsError(try ShaderLibrary.read(at: url)) { error in
            guard case ShaderLibrary.Error.indexInvalid = error else {
                return XCTFail("expected indexInvalid, got \(error)")
            }
        }
    }

    func testAnImageWhoseRootDoesNotOwnEveryEntryIsRefused() throws {
        // A flat library is one folder. An entry the root does not reach is a file the
        // host would never find, so the image is refused rather than silently partial.
        let url = try write(HandBuilt.bytes([
            .root(childCount: 1),
            .file("2222_b.metallib", [1]),
            .file("3333_b.metallib", [2])
        ]), named: "unreachable.img")

        XCTAssertThrowsError(try ShaderLibrary.read(at: url)) { error in
            guard case ShaderLibrary.Error.indexInvalid = error else {
                return XCTFail("expected indexInvalid, got \(error)")
            }
        }
    }

    // MARK: - Verify

    func testVerifyNoticesAFileThatReadsBackWithDifferentBytes() throws {
        let files = [ShaderLibrary.File(name: "4444_b.metallib", bytes: [1, 2, 3])]
        _ = try ShaderLibrary.write(files: files, chain: "1", output: output())

        var different = files
        different[0].bytes = [1, 2, 4]

        XCTAssertThrowsError(try ShaderLibrary.verify(image: output(), expecting: different)) { error in
            guard case ShaderLibrary.Error.verifyMismatch = error else {
                return XCTFail("expected verifyMismatch, got \(error)")
            }
        }
    }

    func testVerifyNoticesAFileThatWasNeverWritten() throws {
        let files = [ShaderLibrary.File(name: "5555_b.metallib", bytes: [1])]
        _ = try ShaderLibrary.write(files: files, chain: "1", output: output())

        let extra = files + [ShaderLibrary.File(name: "6666_b.metallib", bytes: [2])]

        XCTAssertThrowsError(try ShaderLibrary.verify(image: output(), expecting: extra)) { error in
            guard case ShaderLibrary.Error.verifyMismatch = error else {
                return XCTFail("expected verifyMismatch, got \(error)")
            }
        }
    }

    // MARK: - Naming

    func testALibraryFileIsNamedForItsKey() {
        XCTAssertEqual(ShaderLibrary.libraryName(for: "0123456789abcdef"), "0123456789abcdef_b.metallib")
        XCTAssertEqual(ShaderLibrary.reflectionName(for: "0123456789abcdef"), "0123456789abcdef_b.json")
    }

    func testTheKeyIsReadBackOutOfALibraryFileName() {
        XCTAssertEqual(ShaderLibrary.key(ofLibraryName: "0123456789abcdef_b.metallib"), "0123456789abcdef")
        XCTAssertEqual(ShaderLibrary.key(ofLibraryName: "0123456789ABCDEF_b.metallib"), "0123456789abcdef")
        XCTAssertNil(ShaderLibrary.key(ofLibraryName: "0123456789abcdef_b.json"), "a reflection is not a library")
        XCTAssertNil(ShaderLibrary.key(ofLibraryName: "0123456789abcde_b.metallib"), "15 digits is not a key")
        XCTAssertNil(ShaderLibrary.key(ofLibraryName: "0123456789abcdeg_b.metallib"), "g is not a hex digit")
        XCTAssertNil(ShaderLibrary.key(ofLibraryName: "notakey_b.metallib"))
    }

    func testAPullingLibraryIsRecognisedToo() {
        // `shader_lib.py`'s PULLING is `_bp.metallib`, built by dmsh_pull.py for a vertex
        // shader that reads its inputs from a buffer. A reader that knew only `_b.metallib`
        // would report every one of them as an unknown file.
        XCTAssertEqual(ShaderLibrary.pullingSuffix, "_bp.metallib")
        XCTAssertEqual(ShaderLibrary.pullingName(for: "0123456789abcdef"), "0123456789abcdef_bp.metallib")
        XCTAssertEqual(ShaderLibrary.key(ofLibraryName: "0123456789abcdef_bp.metallib"), "0123456789abcdef")
        XCTAssertTrue(ShaderLibrary.isPulling(name: "0123456789abcdef_bp.metallib"))
        XCTAssertFalse(ShaderLibrary.isPulling(name: "0123456789abcdef_b.metallib"))
        // A pulling library is still a `.metallib`, so an app carries it.
        XCTAssertTrue(
            ShaderLibrary.File(name: "0123456789abcdef_bp.metallib", bytes: []).isCarriedByAnApp
        )
        // The marker an image without them carries is a name the loader accepts.
        XCTAssertNoThrow(try ShaderLibrary.check(name: ShaderLibrary.pullingLeftOutMarker))
    }

    func testAChainVersionIsTwelveLowerCaseHexDigits() {
        // `dmsh_chain.py` prints the first 12 hex digits of a sha256 over the chain's own
        // tool sources, and the host is compiled with that value and loads only b-<V>.
        XCTAssertTrue(ShaderLibrary.isChainVersion("0123456789ab"))
        XCTAssertTrue(ShaderLibrary.isChainVersion("ffffffffffff"))
        XCTAssertFalse(ShaderLibrary.isChainVersion("0123456789ABC"), "upper case is not what it prints")
        XCTAssertFalse(ShaderLibrary.isChainVersion("0123456789a"), "11 digits is not a version")
        XCTAssertFalse(ShaderLibrary.isChainVersion("0123456789abc"), "13 digits is not a version")
        XCTAssertFalse(ShaderLibrary.isChainVersion("notahexchain"))
    }

    func testTheImageIsNamedForTheChainVersion() {
        // The host finds the libraries by this name, so it is carried through from
        // `dmsh_chain.py` rather than invented: 12 hex digits, and only b-<V> is loaded.
        XCTAssertEqual(ShaderLibrary.imageName(chain: "0123456789ab"), "b-0123456789ab.img")
        XCTAssertEqual(ShaderLibrary.folderName(chain: "0123456789ab"), "b-0123456789ab")
        XCTAssertEqual(HostBundle.shaderLibraryPath(chain: "0123456789ab"), "msl/b-0123456789ab.img")
    }

    // MARK: - What an app carries

    func testOnlyCompiledLibrariesReflectionsAndTablesAreCarried() {
        // `shader_lib.py`'s APP_SUFFIXES: the Mac build's `.metal` sources are not. The
        // build's own report is a `.json` and is APP_LEAVE_OUT, so the suffix alone would
        // let it through.
        let carried = [
            "0000_b.metallib", "0000_b.json", "shaders.tsv", "0000_b.metal", "notes.txt",
            "0000_b_build.json"
        ].filter { name in
            ShaderLibrary.File(name: name, bytes: []).isCarriedByAnApp
        }

        XCTAssertEqual(carried, ["0000_b.metallib", "0000_b.json", "shaders.tsv"])
    }

    // MARK: - Alignment

    func testAlignmentRoundsUpToTheNextMultiple() {
        XCTAssertEqual(ShaderLibrary.aligned(0), 0)
        XCTAssertEqual(ShaderLibrary.aligned(1), 16)
        XCTAssertEqual(ShaderLibrary.aligned(16), 16)
        XCTAssertEqual(ShaderLibrary.aligned(17), 32)
        XCTAssertEqual(ShaderLibrary.aligned(32), 32)
        XCTAssertEqual(ShaderLibrary.alignment, 16)
    }
}
