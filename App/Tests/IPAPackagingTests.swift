import XCTest
import Foundation
import CryptoKit

/// Tests for the last stage: the `.ipa` a sideloader installs, and the zip writer it is
/// built on.
///
/// **What an IPA has to be, and where that comes from.** A zip whose root holds
/// `Payload/<App>.app`, with the executable keeping its Unix mode so a sideloader unpacks
/// a binary it can run. `dm/ios/tools/pack_ipa.py` and this project's CI both do it that
/// way, and the host's paths inside the bundle come from `dm/ios/Sources/main.m`.
///
/// **The zip is checked by reading it, not by trusting the writer.** Every entry is
/// located through its central directory and its data is inflated and compared with the
/// file on disk, so a header written over its own data — the mistake the writer's first
/// draft made — fails here rather than in somebody's sideloader.
///
/// **What must never be in it.** The game's data. It is mounted from the app's
/// `Documents`, and an IPA carrying it would be a file no phone can install and a copy of
/// the user's game in an archive that is easy to pass on.
final class IPAPackagingTests: XCTestCase {

    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ipa-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    // MARK: - Fixtures

    /// An executable: a real file with the execute bit, since that is what the packager
    /// insists on and what a sideloader needs.
    private func makeExecutable(_ bytes: [UInt8] = Array(repeating: 0xCF, count: 4096)) throws -> URL {
        let url = directory.appendingPathComponent("SwitchForge")
        try Data(bytes).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    /// An `Info.plist` naming an executable, as Xcode generates one.
    private func makeInfoPlist(executable: String, identifier: String = "com.example.game") throws -> URL {
        let url = directory.appendingPathComponent("Info.plist")
        let plist: [String: Any] = [
            "CFBundleExecutable": executable,
            "CFBundleIdentifier": identifier,
            "CFBundleName": executable,
            "CFBundleShortVersionString": "1.0",
            "MinimumOSVersion": "16.0"
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: url)
        return url
    }

    /// A file to place inside the app, at the path it will take.
    private func makeFile(_ path: String, _ bytes: [UInt8]) throws -> HostBundle.Placement {
        let url = directory.appendingPathComponent("staging").appendingPathComponent(path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try Data(bytes).write(to: url)
        return HostBundle.Placement(source: url, path: path)
    }

    private func output() -> URL {
        directory.appendingPathComponent("SwitchForge.ipa")
    }

    /// An app with the four things a bundle has to carry, plus a shader library.
    private func makeApp(appName: String = "SwitchForge", placements: [HostBundle.Placement]? = nil)
        throws -> IPAPackager.App
    {
        let executable = try makeExecutable()
        let plist = try makeInfoPlist(executable: appName)
        let defaultPlacements = [
            try makeFile("dm/tables.bin", Array(repeating: 0x11, count: 200)),
            try makeFile("msl/b-1.img", Array(repeating: 0x22, count: 512)),
            try makeFile("romfs.id", Array("DMROMFSID1 size=1 index=0\n".utf8))
        ]
        return IPAPackager.App(
            appName: appName,
            executable: executable,
            infoPlist: plist,
            placements: placements ?? defaultPlacements,
            modified: Date(timeIntervalSince1970: 1_700_000_000)
        )
    }

    /// The archive's entries, read through the central directory.
    ///
    /// Named `archiveEntries` rather than `entries` so a `let entries = try archiveEntries()`
    /// in a test cannot shadow the call that produces it.
    private func archiveEntries() throws -> [ZipWriter.EntryInfo] {
        try ZipWriter.read(at: output())
    }

    private func contents(_ name: String) throws -> [UInt8] {
        let info = try XCTUnwrap(try archiveEntries().first { $0.name == name }, "\(name) is not in the archive")
        return try ZipWriter.contents(of: info, in: output())
    }

    // MARK: - The archive's shape

    func testTheArchiveIsPayloadWithTheAppInside() throws {
        let app = try makeApp()
        _ = try IPAPackager.write(app, to: output())

        let names = try archiveEntries().map { $0.name }

        XCTAssertTrue(names.contains("Payload/"), "the root folder entry is missing: \(names)")
        XCTAssertTrue(names.contains("Payload/SwitchForge.app/"))
        XCTAssertTrue(names.contains("Payload/SwitchForge.app/SwitchForge"))
        XCTAssertTrue(names.contains("Payload/SwitchForge.app/Info.plist"))
        XCTAssertTrue(names.contains("Payload/SwitchForge.app/romfs.id"))
        XCTAssertTrue(names.contains("Payload/SwitchForge.app/msl/b-1.img"))
        XCTAssertTrue(names.contains("Payload/SwitchForge.app/dm/tables.bin"))
        // Every name has to be the root folder or inside the app: an entry outside
        // `Payload/<App>.app` is a file a sideloader either drops or installs somewhere
        // unexpected.
        for name in names {
            XCTAssertTrue(
                name == "Payload/" || name.hasPrefix("Payload/SwitchForge.app/"),
                "\(name) is outside the app bundle"
            )
        }
    }

    func testEveryFilesBytesComeBackOutOfTheArchive() throws {
        // The whole point: an entry whose local header was written over the start of its
        // data inflates to the wrong bytes, and a reader that only looks at the central
        // directory would not notice.
        let app = try makeApp()
        _ = try IPAPackager.write(app, to: output())

        let executable = try contents("Payload/SwitchForge.app/SwitchForge")
        XCTAssertEqual(executable, Array(repeating: 0xCF, count: 4096))

        let tables = try contents("Payload/SwitchForge.app/dm/tables.bin")
        XCTAssertEqual(tables, Array(repeating: 0x11, count: 200))

        let library = try contents("Payload/SwitchForge.app/msl/b-1.img")
        XCTAssertEqual(library, Array(repeating: 0x22, count: 512))

        let identity = try contents("Payload/SwitchForge.app/romfs.id")
        XCTAssertEqual(String(decoding: identity, as: UTF8.self), "DMROMFSID1 size=1 index=0\n")
    }

    func testEveryFilesRecordedSizeMatchesTheFileOnDisk() throws {
        // The CRC and the sizes in the header have to describe the data that follows it,
        // so a size that disagrees with the source is the signature of a mislaid header.
        let app = try makeApp()
        _ = try IPAPackager.write(app, to: output())

        for info in try archiveEntries() where !info.isDirectory {
            let path = info.name.replacingOccurrences(of: "Payload/SwitchForge.app/", with: "")
            let source: URL
            if path == "SwitchForge" {
                source = app.executable
            } else if path == "Info.plist" {
                source = app.infoPlist
            } else {
                source = try XCTUnwrap(app.placements.first { $0.path == path }?.source)
            }
            let attributes = (try? FileManager.default.attributesOfItem(atPath: source.path)) ?? [:]
            let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
            XCTAssertEqual(info.uncompressedSize, size, "\(info.name) records the wrong size")
            XCTAssertEqual(
                UInt64(try contents(info.name).count), info.uncompressedSize,
                "\(info.name) holds a different number of bytes than its header says"
            )
        }
    }

    func testTheExecutableKeepsItsExecuteBitAndEverythingElseDoesNot() throws {
        // A sideloader unpacks the mode the archive records. An executable recorded as
        // 0644 installs and then fails to launch, with nothing in the log to say why.
        let app = try makeApp()
        _ = try IPAPackager.write(app, to: output())

        for info in try archiveEntries() {
            if info.name == "Payload/SwitchForge.app/SwitchForge" {
                XCTAssertEqual(info.mode & 0o777, 0o755, "the executable is \(String(info.mode, radix: 8))")
            } else if info.isDirectory {
                XCTAssertEqual(info.mode & 0o777, 0o755, "\(info.name) is \(String(info.mode, radix: 8))")
            } else {
                XCTAssertEqual(info.mode & 0o777, 0o644, "\(info.name) is \(String(info.mode, radix: 8))")
            }
        }
    }

    func testEveryFolderComesBeforeTheFilesItHolds() throws {
        let app = try makeApp()
        _ = try IPAPackager.write(app, to: output())

        var seen: Set<String> = []
        for info in try archiveEntries() {
            var prefix = ""
            for component in info.name.split(separator: "/").dropLast() {
                prefix += String(component) + "/"
                XCTAssertTrue(seen.contains(prefix), "\(info.name) comes before its folder \(prefix)")
            }
            if info.isDirectory { seen.insert(info.name) }
        }
    }

    func testTheArchiveHasNoDuplicateEntries() throws {
        let app = try makeApp()
        _ = try IPAPackager.write(app, to: output())

        let names = try archiveEntries().map { $0.name }
        XCTAssertEqual(names.count, Set(names).count, "an archive with a duplicate name installs one of the two")
    }

    func testTheResultReportsWhatWasWritten() throws {
        let app = try makeApp()
        let result = try IPAPackager.write(app, to: output())

        XCTAssertEqual(result.appPath, "Payload/SwitchForge.app")
        XCTAssertEqual(result.path, output().path)
        XCTAssertEqual(result.entryCount, try archiveEntries().count)
        // Four folder entries (Payload, the app, dm and msl) plus the executable, the
        // property list and the three placements.
        XCTAssertEqual(result.fileCount, 5)
        XCTAssertGreaterThan(result.uncompressedBytes, 0)
        // Every step is a claim about work that happened, so the read-back is one of them.
        XCTAssertTrue(result.steps.contains { $0.title.contains("read back") })
    }

    func testNoPartFileIsLeftBehind() throws {
        let app = try makeApp()
        _ = try IPAPackager.write(app, to: output())

        XCTAssertTrue(FileManager.default.fileExists(atPath: output().path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: output().path + ".part"))
    }

    // MARK: - What must never be in the archive

    func testTheGameDataImageIsRefusedByName() throws {
        // The host mounts the image from the app's Documents, and SwitchForge keeps it out
        // of the app. One source file serves every case: the names differ only in letter
        // case, and on a case-insensitive volume two of them cannot exist side by side, so
        // the guard is checked directly rather than by writing four files.
        let holder = try makeFile("staging/holder.bin", [1, 2, 3])
        for name in ["romfs.img", "RomFS.img", "ROMFS.IMG", "archive.json", "aoc/1.img"] {
            let placement = HostBundle.Placement(source: holder.source, path: name)
            XCTAssertThrowsError(
                try IPAPackager.check(notGameData: placement, image: nil),
                "\(name) should be refused"
            ) { error in
                guard case IPAPackager.Error.gameDataInApp = error else {
                    return XCTFail("expected gameDataInApp for \(name), got \(error)")
                }
            }
        }
        // A name that only looks similar is not refused: the guard is exact, not a prefix.
        XCTAssertNoThrow(try IPAPackager.check(
            notGameData: HostBundle.Placement(source: holder.source, path: "dm/romfs.id.bak"),
            image: nil
        ))
    }

    func testARefusedBuildLeavesNoArchiveBehind() throws {
        let placement = try makeFile("romfs.img", [1, 2, 3])
        let app = try makeApp(placements: [placement])

        XCTAssertThrowsError(try IPAPackager.write(app, to: output())) { error in
            guard case IPAPackager.Error.gameDataInApp = error else {
                return XCTFail("expected gameDataInApp, got \(error)")
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output().path),
                       "a refused build left an archive behind")
    }

    func testTheGameDataImageIsRefusedUnderAnotherName() throws {
        // A rename is not a reason to let it through: the source file is the image, so
        // what it is called inside the app does not change what it is.
        let image = directory.appendingPathComponent("romfs.img")
        try Data(repeating: 0x33, count: 64).write(to: image)
        let placement = HostBundle.Placement(source: image, path: "dm/data.bin")
        var app = try makeApp(placements: [placement])
        app.gameDataImage = image

        XCTAssertThrowsError(try IPAPackager.write(app, to: output())) { error in
            guard case IPAPackager.Error.gameDataInApp = error else {
                return XCTFail("expected gameDataInApp, got \(error)")
            }
        }
    }

    func testAFileUnderAGameDataFolderIsRefused() throws {
        let placement = try makeFile("aoc/2.img", [1])
        let app = try makeApp(placements: [placement])

        XCTAssertThrowsError(try IPAPackager.write(app, to: output())) { error in
            guard case IPAPackager.Error.gameDataInApp = error else {
                return XCTFail("expected gameDataInApp, got \(error)")
            }
        }
    }

    // MARK: - Refusals before anything is written

    func testAnExecutableWithoutItsExecuteBitIsRefused() throws {
        let executable = try makeExecutable()
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: executable.path)
        let app = IPAPackager.App(
            appName: "SwitchForge",
            executable: executable,
            infoPlist: try makeInfoPlist(executable: "SwitchForge")
        )

        XCTAssertThrowsError(try IPAPackager.write(app, to: output())) { error in
            guard case IPAPackager.Error.notAnApp(let why) = error else {
                return XCTFail("expected notAnApp, got \(error)")
            }
            XCTAssertTrue(why.contains("executable"), "the message has to say what is wrong: \(why)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output().path))
    }

    func testAnEmptyExecutableIsRefused() throws {
        let executable = try makeExecutable([])
        let app = IPAPackager.App(
            appName: "SwitchForge",
            executable: executable,
            infoPlist: try makeInfoPlist(executable: "SwitchForge")
        )

        XCTAssertThrowsError(try IPAPackager.write(app, to: output())) { error in
            guard case IPAPackager.Error.notAnApp = error else {
                return XCTFail("expected notAnApp, got \(error)")
            }
        }
    }

    func testAnExecutableThatIsNotOnDiskIsRefused() throws {
        let app = IPAPackager.App(
            appName: "SwitchForge",
            executable: directory.appendingPathComponent("absent"),
            infoPlist: try makeInfoPlist(executable: "SwitchForge")
        )

        XCTAssertThrowsError(try IPAPackager.write(app, to: output())) { error in
            guard case IPAPackager.Error.notAnApp = error else {
                return XCTFail("expected notAnApp, got \(error)")
            }
        }
    }

    func testAPropertyListNamingAnotherExecutableIsRefused() throws {
        // iOS reads `CFBundleExecutable` and looks for that file. A plist that disagrees
        // with the app's name installs and then crashes at launch with no useful message,
        // which is exactly what a packaging stage has to catch first.
        let app = IPAPackager.App(
            appName: "SwitchForge",
            executable: try makeExecutable(),
            infoPlist: try makeInfoPlist(executable: "SomethingElse")
        )

        XCTAssertThrowsError(try IPAPackager.write(app, to: output())) { error in
            guard case IPAPackager.Error.notAnApp(let why) = error else {
                return XCTFail("expected notAnApp, got \(error)")
            }
            XCTAssertTrue(why.contains("SomethingElse"), "the message has to name both: \(why)")
        }
    }

    func testAPropertyListWithoutAnExecutableIsRefused() throws {
        let url = directory.appendingPathComponent("noexec.plist")
        let data = try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleIdentifier": "com.example.x"], format: .xml, options: 0
        )
        try data.write(to: url)
        let app = IPAPackager.App(appName: "SwitchForge", executable: try makeExecutable(), infoPlist: url)

        XCTAssertThrowsError(try IPAPackager.write(app, to: output())) { error in
            guard case IPAPackager.Error.notAnApp(let why) = error else {
                return XCTFail("expected notAnApp, got \(error)")
            }
            XCTAssertTrue(why.contains("CFBundleExecutable"), "the message has to name the key: \(why)")
        }
    }

    func testAPropertyListThatIsNotAPropertyListIsRefused() throws {
        let url = directory.appendingPathComponent("garbage.plist")
        try Data("this is not a plist".utf8).write(to: url)
        let app = IPAPackager.App(appName: "SwitchForge", executable: try makeExecutable(), infoPlist: url)

        XCTAssertThrowsError(try IPAPackager.write(app, to: output())) { error in
            guard case IPAPackager.Error.notAnApp = error else {
                return XCTFail("expected notAnApp, got \(error)")
            }
        }
    }

    func testAnAppNameThatIsNotAFolderNameIsRefused() throws {
        for name in ["", ".hidden", "a/b", "a:b", ".", ".."] {
            XCTAssertThrowsError(try IPAPackager.check(appName: name), "\"\(name)\" should be refused") { error in
                guard case IPAPackager.Error.invalidAppName = error else {
                    return XCTFail("expected invalidAppName for \"\(name)\", got \(error)")
                }
            }
        }
        XCTAssertNoThrow(try IPAPackager.check(appName: "SwitchForge"))
        XCTAssertNoThrow(try IPAPackager.check(appName: "The King is Watching"))
    }

    func testAPlacementThatClimbsOutOfTheBundleIsRefused() throws {
        let placement = HostBundle.Placement(
            source: try makeExecutable(), path: "../outside.bin"
        )
        let app = try makeApp(placements: [placement])

        XCTAssertThrowsError(try IPAPackager.write(app, to: output())) { error in
            guard case HostBundle.Error.invalidPath = error else {
                return XCTFail("expected invalidPath, got \(error)")
            }
        }
    }

    // MARK: - The zip writer itself

    func testAStoredEntryIsWrittenVerbatim() throws {
        // Data that does not compress is stored, and stored data has to come back byte for
        // byte: an already-compressed payload is the normal case for a shader library.
        // The comparison is by digest, not by array: a failure prints one line instead of
        // two 64 KB literals into the CI log.
        var bytes = [UInt8](repeating: 0, count: 65536)
        var state: UInt64 = 0x2545_F491_4F6C_DD1D
        for index in bytes.indices {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            bytes[index] = UInt8(truncatingIfNeeded: state)
        }
        let source = directory.appendingPathComponent("random.bin")
        try Data(bytes).write(to: source)

        let result = try ZipWriter.write(
            entries: [.file("random.bin", at: source)],
            to: output()
        )

        let info = try XCTUnwrap(try archiveEntries().first)
        XCTAssertEqual(info.method, ZipWriter.Method.stored.rawValue)
        XCTAssertEqual(info.uncompressedSize, UInt64(bytes.count))
        XCTAssertEqual(info.compressedSize, UInt64(bytes.count), "a stored entry is its own size")
        let read = try contents("random.bin")
        XCTAssertEqual(read.count, bytes.count)
        XCTAssertEqual(Self.digest(read), Self.digest(bytes), "the stored bytes came back changed")
        XCTAssertEqual(result.fileCount, 1)
    }

    func testACompressibleEntryIsDeflatedAndComesBackWhole() throws {
        let bytes = Array(repeating: UInt8(ascii: "A"), count: 100_000)
        let source = directory.appendingPathComponent("plain.txt")
        try Data(bytes).write(to: source)

        _ = try ZipWriter.write(entries: [.file("plain.txt", at: source)], to: output())

        let info = try XCTUnwrap(try archiveEntries().first)
        XCTAssertEqual(info.method, ZipWriter.Method.deflated.rawValue)
        XCTAssertLessThan(info.compressedSize, info.uncompressedSize)
        let read = try contents("plain.txt")
        XCTAssertEqual(read.count, bytes.count)
        XCTAssertEqual(Self.digest(read), Self.digest(bytes), "the inflated bytes do not match")
    }

    func testTheCRCIsTheOneTheDataHas() throws {
        // The CRC is computed as the file streams in, so a mistake there means the header
        // describes bytes that are not in the archive. It is checked against a value
        // computed here, not against the writer's own.
        let bytes = Array("123456789".utf8)
        let source = directory.appendingPathComponent("crc.txt")
        try Data(bytes).write(to: source)

        _ = try ZipWriter.write(entries: [.file("crc.txt", at: source)], to: output())

        let info = try XCTUnwrap(try archiveEntries().first)
        // The CRC-32 of "123456789" is a published check value.
        XCTAssertEqual(info.crc, 0xCBF4_3926)
        XCTAssertEqual(info.crc, Self.crc32(bytes))
    }

    func testAnEntryOverAChunkBoundarySurvives() throws {
        // Files are read and deflated in 1 MB pieces. A file that crosses that boundary
        // exercises the second piece and the finish of the stream, which is where a
        // stream that is closed too early loses its tail.
        let chunk = ZipWriter.chunkSize
        var bytes = [UInt8](repeating: 0, count: chunk + 12345)
        for index in bytes.indices { bytes[index] = UInt8(truncatingIfNeeded: index &* 31 &+ 7) }
        let source = directory.appendingPathComponent("big.bin")
        try Data(bytes).write(to: source)

        _ = try ZipWriter.write(entries: [.file("big.bin", at: source)], to: output())

        let info = try XCTUnwrap(try archiveEntries().first)
        XCTAssertEqual(info.uncompressedSize, UInt64(bytes.count))
        let read = try contents("big.bin")
        XCTAssertEqual(read.count, bytes.count)
        XCTAssertEqual(Self.digest(read), Self.digest(bytes), "the bytes across the chunk boundary changed")
    }

    func testAnEmptyFileIsAnEntryOfItsOwn() throws {
        let source = directory.appendingPathComponent("empty.bin")
        try Data().write(to: source)

        _ = try ZipWriter.write(entries: [.file("empty.bin", at: source)], to: output())

        let info = try XCTUnwrap(try archiveEntries().first)
        XCTAssertEqual(info.uncompressedSize, 0)
        XCTAssertEqual(info.compressedSize, 0)
        XCTAssertEqual(try contents("empty.bin"), [])
    }

    func testANonAsciiNameIsFlaggedAsUtf8() throws {
        // Without the flag a reader would decode the name in whatever code page it likes,
        // and the file would land under a different name than the one the app looks for.
        let source = directory.appendingPathComponent("unicode.bin")
        try Data([1, 2, 3]).write(to: source)
        let name = "données/日本語.bin"

        _ = try ZipWriter.write(entries: [.file(name, at: source)], to: output())

        let bytes = [UInt8](try Data(contentsOf: output()))
        // The local header's flag field is at offset 6; the entry starts at 0.
        XCTAssertEqual(UInt16(bytes[6]) | UInt16(bytes[7]) << 8, 0x0800)
        XCTAssertEqual(try archiveEntries().first?.name, name)
        XCTAssertEqual(try contents(name), [1, 2, 3])
    }

    func testAnEntryNameThatIsAbsoluteOrClimbsOutIsRefused() throws {
        let source = directory.appendingPathComponent("f")
        try Data([1]).write(to: source)

        for name in ["/absolute", "../escape", "a/../../b", "a//b", ""] {
            XCTAssertThrowsError(
                try ZipWriter.write(entries: [.file(name, at: source)], to: output()),
                "\"\(name)\" should be refused"
            ) { error in
                guard case ZipWriter.Error.invalidName = error else {
                    return XCTFail("expected invalidName for \"\(name)\", got \(error)")
                }
            }
        }
    }

    func testAFolderEntryNeedsItsTrailingSlash() throws {
        let source = directory.appendingPathComponent("f")
        try Data([1]).write(to: source)

        XCTAssertThrowsError(
            try ZipWriter.write(
                entries: [ZipWriter.Entry(name: "folder", source: nil, isDirectory: true,
                                          mode: 0o040755, modified: Date())],
                to: output()
            )
        ) { error in
            guard case ZipWriter.Error.invalidName = error else {
                return XCTFail("expected invalidName, got \(error)")
            }
        }
        // The factory adds it, so the same folder through it is accepted.
        XCTAssertNoThrow(try ZipWriter.write(
            entries: [.folder("folder"), .file("folder/a", at: source)], to: output()
        ))
    }

    func testAnArchiveWithNoEntriesIsRefused() {
        XCTAssertThrowsError(try ZipWriter.write(entries: [], to: output())) { error in
            guard case ZipWriter.Error.noEntries = error else {
                return XCTFail("expected noEntries, got \(error)")
            }
        }
    }

    func testAnEntryWhoseSourceIsMissingIsRefused() throws {
        let missing = directory.appendingPathComponent("absent.bin")

        XCTAssertThrowsError(try ZipWriter.write(entries: [.file("a.bin", at: missing)], to: output())) {
            error in
            guard case ZipWriter.Error.missingSource = error else {
                return XCTFail("expected missingSource, got \(error)")
            }
        }
    }

    func testTwoEntriesWithOneNameAreRefused() throws {
        let source = directory.appendingPathComponent("f")
        try Data([1]).write(to: source)

        XCTAssertThrowsError(
            try ZipWriter.write(entries: [.file("a.bin", at: source), .file("a.bin", at: source)],
                                to: output())
        ) { error in
            guard case ZipWriter.Error.duplicateName = error else {
                return XCTFail("expected duplicateName, got \(error)")
            }
        }
    }

    func testTheDosTimestampIsTheOneTheEntryAskedFor() throws {
        // An entry's date is what an installed app shows in Files, so it has to be the
        // date the packager passed rather than the moment the archive was written. The
        // expected value is built from the same calendar `dosStamp` reads, so this pins
        // the bit layout without depending on the machine's time zone.
        let source = directory.appendingPathComponent("f")
        try Data([1]).write(to: source)
        var components = DateComponents()
        components.year = 2023
        components.month = 11
        components.day = 14
        components.hour = 10
        components.minute = 30
        components.second = 20
        let modified = try XCTUnwrap(Calendar(identifier: .gregorian).date(from: components))

        _ = try ZipWriter.write(entries: [.file("a.bin", at: source, modified: modified)], to: output())

        let bytes = [UInt8](try Data(contentsOf: output()))
        let time = UInt16(bytes[10]) | UInt16(bytes[11]) << 8
        let date = UInt16(bytes[12]) | UInt16(bytes[13]) << 8
        // DOS time: hour << 11 | minute << 5 | second / 2. DOS date: (year - 1980) << 9
        // | month << 5 | day. The fields are compared one at a time because a Swift tuple
        // does not conform to Equatable, so `XCTAssertEqual` cannot take one.
        let stamp = ZipWriter.dosStamp(modified)
        XCTAssertEqual(time, (10 << 11) | (30 << 5) | (20 / 2))
        XCTAssertEqual(date, (43 << 9) | (11 << 5) | 14)
        XCTAssertEqual(time, stamp.time)
        XCTAssertEqual(date, stamp.date)
    }

    // MARK: - Helpers

    /// A digest, so a failed byte comparison prints one line instead of two literals.
    private static func digest(_ bytes: [UInt8]) -> String {
        SHA256.hash(data: Data(bytes)).map { String(format: "%02x", $0) }.joined()
    }

    /// The CRC-32 zip uses, computed from the polynomial rather than from the writer.
    private static func crc32(_ bytes: [UInt8]) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in bytes {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1
            }
        }
        return crc ^ 0xFFFF_FFFF
    }
}
