import XCTest
import Foundation
import CryptoKit

final class KingCompatibilityPreflightTests: XCTestCase {
    private var directory: URL!
    private let titleID: UInt64 = 0x0100_0000_0000_0001
    private let supported: [UInt8] = [
        0xab, 0x62, 0xfe, 0x8e, 0xdd, 0x07, 0xa6, 0xa2,
        0x93, 0xf8, 0x85, 0xd5, 0x43, 0x59, 0xe5, 0x59
    ]

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("king-preflight-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    func testCNMTReadsVersionAndProgramRecordNotTheFirstContent() throws {
        let hash = [UInt8](repeating: 0xA7, count: 32)
        let largeContentSize: UInt64 = 0xA5_0123_4567_89
        let parsed = try ApplicationCNMT.read(cnmt(hash: hash, size: largeContentSize, version: 0x02030405))
        XCTAssertEqual(parsed.titleID, titleID)
        XCTAssertEqual(parsed.version, 0x02030405)
        XCTAssertEqual(parsed.programs.count, 1)
        XCTAssertEqual(parsed.programs[0].hash, hash)
        XCTAssertEqual(parsed.programs[0].size, largeContentSize)
        XCTAssertEqual(parsed.programs[0].idOffset, 7)
        XCTAssertEqual(parsed.programs[0].contentID, [UInt8](repeating: 0x42, count: 16))
    }

    func testCNMTRejectsTruncationUnsupportedTypeAndInflatedRecords() throws {
        let good = cnmt(hash: [UInt8](repeating: 1, count: 32), size: 0xC00)
        for length in [0, 0x1F, 0x30, good.count - 1] {
            XCTAssertThrowsError(try ApplicationCNMT.read(Array(good.prefix(length))))
        }
        var patch = good
        patch[0xC] = 0x81
        XCTAssertThrowsError(try ApplicationCNMT.read(patch))
        var inflated = good
        inflated[0x10] = 0xFF
        inflated[0x11] = 0xFF
        XCTAssertThrowsError(try ApplicationCNMT.read(inflated))
        var extended = good
        extended[0xE] = 0x18
        XCTAssertThrowsError(try ApplicationCNMT.read(extended))
    }

    func testProductionCNMTMayRetainANonRecomputedDevelopmentDigest() throws {
        var bytes = cnmt(hash: [UInt8](repeating: 1, count: 32), size: 0xC00, version: 19)
        bytes.replaceSubrange((bytes.count - 0x20)..<bytes.count, with: [UInt8](repeating: 0xB5, count: 0x20))
        XCTAssertEqual(try ApplicationCNMT.read(bytes).version, 19)
    }

    func testCNMTRejectsMissingProgramRecordEvenWithValidDigest() throws {
        var bytes = cnmt(hash: [UInt8](repeating: 1, count: 32), size: 0xC00)
        bytes[0x30 + 0x38 + 0x36] = 3
        sign(&bytes)
        XCTAssertThrowsError(try ApplicationCNMT.read(bytes))
    }

    func testCompressedContainersRefusedBeforeOpeningFile() {
        for name in ["unreadable.NSZ", "unreadable.xCz"] {
            XCTAssertThrowsError(try KingCompatibilityPreflight.validateContainer(url: directory.appendingPathComponent(name))) {
                XCTAssertTrue($0.localizedDescription.contains("unsupported"))
                XCTAssertTrue($0.localizedDescription.contains("version unknown/cannot verify"))
            }
        }
        XCTAssertNoThrow(try KingCompatibilityPreflight.validateContainer(url: directory.appendingPathComponent("base.nsp")))
    }

    func testSelectedEncryptedProgramIsBoundToVerifiedMetaAndExactSubsdk() throws {
        let fixture = try package(version: 0x10203)
        let identity = try read(fixture)
        let output = directory.appendingPathComponent("ExeFS")
        let result = try ExeFSExtractor.extract(
            package: fixture.url, scan: fixture.scan, member: fixture.member,
            header: try XCTUnwrap(fixture.member.header), keys: fixture.keys, output: output
        )
        XCTAssertNotEqual(result.moduleBuildID, KingCompatibilityPreflight.supportedBuildID)
        let preflight = try KingCompatibilityPreflight.verify(identity: identity, exefs: output, extractedFiles: result.files.map { $0.name })
        XCTAssertEqual(identity.applicationVersion, 0x10203)
        XCTAssertEqual(preflight.buildID, "ab62fe8edd07a6a293f885d54359e559")
        XCTAssertTrue(preflight.summary.contains("application CNMT version 66051"))
        XCTAssertTrue(preflight.summary.contains("selected.nsp"))
        XCTAssertTrue(preflight.summary.contains("0100000000000001"))
        XCTAssertTrue(preflight.summary.contains("program-with-arbitrary-name.bin"))
    }

    func testCNMTVersionZeroIsKnownAndNotAnInventedVersionRequirement() throws {
        let identity = try read(package(version: 0))
        XCTAssertEqual(identity.applicationVersion, 0)
        let output = try extracted(subsdk: module(id: supported))
        XCTAssertNoThrow(try KingCompatibilityPreflight.verify(identity: identity, exefs: output, extractedFiles: ["subsdk1"]))
    }

    func testMissingMetaExplicitlyRefusesUnknownVersion() throws {
        let fixture = try package(includeMeta: false)
        XCTAssertThrowsError(try read(fixture)) {
            XCTAssertTrue($0.localizedDescription.contains("version unknown/cannot verify"))
            XCTAssertTrue($0.localizedDescription.contains("selected.nsp"))
        }
    }

    func testRenamedProgramCannotBorrowAnotherNCAContentVersion() throws {
        let fixture = try package(wrongProgramHash: true)
        XCTAssertThrowsError(try read(fixture)) {
            XCTAssertTrue($0.localizedDescription.contains("actual selected NCA"))
        }
    }

    func testWrongCNMTTitleAndAmbiguousMetadataRefuse() throws {
        XCTAssertThrowsError(try read(package(wrongTitle: true)))
        XCTAssertThrowsError(try read(package(duplicateMeta: true)))
    }

    func testCorruptMetaBlockCannotSupplyVersion() throws {
        XCTAssertThrowsError(try read(package(corruptMeta: true))) {
            XCTAssertTrue($0.localizedDescription.contains("version unknown/cannot verify"))
            XCTAssertTrue($0.localizedDescription.contains("SHA-256"))
        }
    }

    func testCancellationRefusesBeforeMetadataWork() throws {
        let fixture = try package()
        XCTAssertThrowsError(try KingCompatibilityPreflight.readIdentity(
            package: fixture.url, scan: fixture.scan, member: fixture.member, keys: fixture.keys, isCancelled: { true }
        )) {
            XCTAssertTrue($0.localizedDescription.contains("cancelled"))
        }
    }

    func testMatchingMainDoesNotMakeWrongSubsdkSupported() throws {
        let identity = try read(package())
        let output = try extracted(subsdk: module(id: [UInt8](repeating: 0x11, count: 16)))
        try Data(module(id: supported)).write(to: output.appendingPathComponent("main"))
        XCTAssertThrowsError(try KingCompatibilityPreflight.verify(identity: identity, exefs: output, extractedFiles: ["main", "subsdk1"])) {
            XCTAssertTrue($0.localizedDescription.contains("11111111111111111111111111111111"))
            XCTAssertTrue($0.localizedDescription.contains(KingCompatibilityPreflight.supportedBuildID))
            XCTAssertTrue($0.localizedDescription.contains("application CNMT version"))
        }
    }

    func testMissingDuplicateStaleZeroAndTruncatedSubsdkRefuse() throws {
        let identity = try read(package())
        let output = try extracted(subsdk: module(id: supported))
        for files in [["main"], ["subsdk1", "subsdk1"]] {
            XCTAssertThrowsError(try KingCompatibilityPreflight.verify(identity: identity, exefs: output, extractedFiles: files))
        }
        for bytes in [module(id: [UInt8](repeating: 0, count: 16)), [UInt8](repeating: 0, count: 0x80)] {
            try Data(bytes).write(to: output.appendingPathComponent("subsdk1"))
            XCTAssertThrowsError(try KingCompatibilityPreflight.verify(identity: identity, exefs: output, extractedFiles: ["subsdk1"]))
        }
    }

    func testRenamedNSZWithNCZMembersIsExplicitlyUnsupported() throws {
        var fixture = try package()
        fixture.scan.members[0].name = "compressed.ncz"
        XCTAssertThrowsError(try KingCompatibilityPreflight.validateContainer(url: fixture.url, scan: fixture.scan)) {
            XCTAssertTrue($0.localizedDescription.contains("NCZ members"))
        }
    }

    func testMetaSectionOutsideMemberRefusesBeforeUnboundedAllocation() throws {
        var fixture = try package()
        let index = try XCTUnwrap(fixture.scan.members.firstIndex { $0.header?.contentType == .meta })
        fixture.scan.members[index].header?.sectionStartOffsets[0] = (6, UInt32.max)
        XCTAssertThrowsError(try read(fixture)) {
            XCTAssertTrue($0.localizedDescription.contains("bounded preflight budget"))
        }
    }

    func testUnreadableMetaSectionCannotSupplyAVersion() throws {
        var fixture = try package()
        fixture.keys = try KeySet.parse("header_key = " + String(repeating: "00", count: 32))
        XCTAssertThrowsError(try read(fixture)) {
            XCTAssertTrue($0.localizedDescription.contains("version unknown/cannot verify"))
        }
    }

    private typealias Fixture = (url: URL, scan: PackageScan, member: PackageScan.Member, keys: KeySet)

    private func package(
        version: UInt32 = 17, includeMeta: Bool = true, wrongProgramHash: Bool = false,
        wrongTitle: Bool = false, duplicateMeta: Bool = false, corruptMeta: Bool = false,
        metaMode: SyntheticPackage.Mode = .standardCTR
    ) throws -> Fixture {
        let program = try SyntheticPackage.build(files: [
            ("main", module(id: [UInt8](repeating: 0x11, count: 16))), ("subsdk1", module(id: supported))
        ], mode: .standardCTR)
        var files: [(name: String, bytes: [UInt8])] = [("program-with-arbitrary-name.bin", program.nca)]
        if includeMeta {
            let hash = wrongProgramHash ? [UInt8](repeating: 0x22, count: 32) : Array(SHA256.hash(data: Data(program.nca)))
            let metadata = cnmt(hash: hash, size: UInt64(program.nca.count), version: version,
                                title: wrongTitle ? titleID + 1 : titleID)
            let meta = try SyntheticPackage.build(files: [("Application.cnmt", metadata)], mode: metaMode,
                                                   corruptLastDataByte: corruptMeta)
            var header = try AESXTS.decrypt(Array(meta.nca.prefix(0xC00)), key: meta.headerKey)
            header[0x205] = 1
            let encrypted = try AESXTS.encrypt(header, key: meta.headerKey)
            var nca = meta.nca
            nca.replaceSubrange(0..<0xC00, with: encrypted)
            files.append(("metadata.bin", nca))
            if duplicateMeta { files.append(("duplicate.bin", nca)) }
            if metaMode == .rightsIDCTR {
                let ticket = try PFS0.read(reader: { offset, count in
                    let start = Int(offset)
                    return Array(meta.nsp[start..<min(meta.nsp.count, start + count)])
                }, fileSize: UInt64(meta.nsp.count)).entries.first { $0.name.hasSuffix(".tik") }
                let entry = try XCTUnwrap(ticket)
                let start = Int(entry.absoluteOffset)
                files.append(("ticket.tik", Array(meta.nsp[start..<(start + Int(entry.size))])))
            }
        }
        let url = directory.appendingPathComponent("selected.nsp")
        try Data(SyntheticPackage.makePFS0(files: files)).write(to: url)
        let keys = try program.keySet()
        let scan = try PackageScanner.scan(url: url, keys: keys)
        return (url, scan, try XCTUnwrap(scan.programNCA), keys)
    }

    private func read(_ fixture: Fixture) throws -> KingCompatibilityPreflight.Identity {
        try KingCompatibilityPreflight.readIdentity(package: fixture.url, scan: fixture.scan, member: fixture.member, keys: fixture.keys)
    }

    private func cnmt(hash: [UInt8], size: UInt64, version: UInt32 = 17, title: UInt64? = nil) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 0x30 + 2 * 0x38 + 0x20)
        SyntheticPackage.put(&bytes, 0, SyntheticPackage.u64(title ?? titleID))
        SyntheticPackage.put(&bytes, 8, SyntheticPackage.u32(version))
        bytes[0xC] = 0x80
        bytes[0xE] = 0x10
        bytes[0x10] = 2
        bytes[0x30 + 0x36] = 3
        let start = 0x30 + 0x38
        SyntheticPackage.put(&bytes, start, hash)
        SyntheticPackage.put(&bytes, start + 0x20, [UInt8](repeating: 0x42, count: 16))
        SyntheticPackage.put(&bytes, start + 0x30, Array(SyntheticPackage.u64(size).prefix(6)))
        bytes[start + 0x36] = 1
        bytes[start + 0x37] = 7
        sign(&bytes)
        return bytes
    }

    private func sign(_ bytes: inout [UInt8]) {
        let start = bytes.count - 0x20
        let digest = Array(SHA256.hash(data: Data(bytes[..<start])))
        bytes.replaceSubrange(start..<bytes.count, with: digest)
    }

    private func module(id: [UInt8]) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 0x10C)
        SyntheticPackage.put(&bytes, 0, Array("NSO0".utf8))
        SyntheticPackage.put(&bytes, 4, SyntheticPackage.u32(1))
        for index in 0..<3 {
            let start = 0x10 + index * 0x10
            SyntheticPackage.put(&bytes, start, SyntheticPackage.u32(UInt32(0x100 + index * 4)))
            SyntheticPackage.put(&bytes, start + 4, SyntheticPackage.u32(UInt32(index * 0x1000)))
            SyntheticPackage.put(&bytes, start + 8, SyntheticPackage.u32(4))
        }
        SyntheticPackage.put(&bytes, 0x40, id)
        SyntheticPackage.put(&bytes, 0x50, [UInt8](repeating: 0xEE, count: 16))
        return bytes
    }

    private func extracted(subsdk: [UInt8]) throws -> URL {
        let output = directory.appendingPathComponent("ExeFS")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try Data(subsdk).write(to: output.appendingPathComponent("subsdk1"))
        return output
    }

    func testMetaRightsIDUsesMatchingTicket() throws {
        let identity = try read(package(version: 23, metaMode: .rightsIDCTR))
        XCTAssertEqual(identity.applicationVersion, 23)
    }
}
