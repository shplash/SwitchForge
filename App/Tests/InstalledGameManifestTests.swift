import XCTest

final class InstalledGameManifestTests: XCTestCase {

    private func indexedPayload() throws -> Data {
        var patched = [UInt8](repeating: 0, count: 0x14000)
        func store32(_ offset: Int, _ value: UInt32) {
            for i in 0..<4 { patched[offset + i] = UInt8(truncatingIfNeeded: value >> (i * 8)) }
        }
        store32(4, 0x1000)
        patched.replaceSubrange(0x1000..<0x1004, with: "MOD0".utf8)
        store32(0x1008, 0x5000)
        store32(0x100c, 0x7000)
        let identities = [
            ("main", "00112233445566778899aabbccddeeff"),
            ("sdk", "ffeeddccbbaa99887766554433221100")
        ]
        let modules = try identities.map { name, buildID in
            try EmbedPlanner.plan(
                fixups: """
                # PATCH_OFF\t0x10000
                # KEY_PAGE_OFF\t0x8000
                # KEY_PAGE_SIZE\t0x4000
                # TEXT_END\t0x1000
                # RO_OFF\t0x4000
                # DATA_OFF\t0x8000
                # BUILD_ID\t\(buildID)
                # KEY_K18_IDX\t4
                # KEY_KTLS_IDX\t7
                # KEY_KTLR_IDX\t11
                # KEY_KGATE_IDX\t15
                """,
                patched: patched,
                name: name,
                gates: name == "main" ? "0x10020\tsvc\t64\t0x100\n" : ""
            )
        }
        let embedded = try EmbedPlanner.embed(for: EmbedPlanner.Plan(modules: modules))
        // The payload omits trailing zeros already provided by __dmcode. The reader
        // validates piece extents against the full section, just as packaging does.
        var section = embedded.payload
        section.append(contentsOf: repeatElement(0, count: embedded.trimmedTail))
        return Data(section)
    }

    func testEmbeddedModulesReadsEveryModuleAndGateCount() throws {
        let snapshot = try InstalledGameManifest.embeddedModules(in: indexedPayload())
        XCTAssertEqual(snapshot.modules, [
            InstalledGameManifest.Module(name: "main", buildID: "00112233445566778899aabbccddeeff"),
            InstalledGameManifest.Module(name: "sdk", buildID: "ffeeddccbbaa99887766554433221100")
        ])
        XCTAssertEqual(snapshot.gateCount, 1)
    }

    func testEmbeddedModulesRejectsEmptyIndex() {
        XCTAssertThrowsError(try InstalledGameManifest.embeddedModules(in: Data()))
    }

    func testEmbeddedModulesRejectsTruncatedIndex() throws {
        let payload = try indexedPayload()
        XCTAssertThrowsError(try InstalledGameManifest.embeddedModules(in: Data(payload.prefix(64))))
    }

    func testEmbeddedModulesRejectsMissingReservedTail() throws {
        let section = try indexedPayload()
        XCTAssertEqual(section.last, 0, "the fixture ends in reserved zero-filled bytes")
        XCTAssertThrowsError(try InstalledGameManifest.embeddedModules(in: Data(section.dropLast()))) { error in
            guard case InstalledGameManifest.Failure.invalid(let reason) = error else {
                return XCTFail("Expected invalid, got \(error)")
            }
            XCTAssertTrue(reason.contains("outside the reservation"))
        }
    }

    func testEmbeddedModulesRejectsUnsupportedIndex() throws {
        var payload = try indexedPayload()
        payload[8] = 4
        XCTAssertThrowsError(try InstalledGameManifest.embeddedModules(in: payload))
    }

    func testValidManifestPassesValidation() throws {
        let manifest = InstalledGameManifest(
            game: GameRecord(
                titleID: "0100F2B023A26000",
                name: "The King is Watching",
                version: "1.0.0",
                buildID: "ab62fe8edd07a6a293f885d54359e559",
                files: [],
                notes: []
            ),
            modules: [
                InstalledGameManifest.Module(name: "rtld", buildID: "00000000000000000000000000000001"),
                InstalledGameManifest.Module(name: "main", buildID: "00000000000000000000000000000002"),
                InstalledGameManifest.Module(name: "subsdk0", buildID: "00000000000000000000000000000003"),
                InstalledGameManifest.Module(name: "subsdk1", buildID: "ab62fe8edd07a6a293f885d54359e559"),
                InstalledGameManifest.Module(name: "sdk", buildID: "00000000000000000000000000000005")
            ],
            gateCount: 108,
            codeSHA256: String(repeating: "a", count: 64),
            gateSHA256: String(repeating: "b", count: 64),
            romFSIdentity: "DMROMFSID1 title=0100F2B023A26000 version=1.0.0 build=ab62fe8edd07a6a293f885d54359e559 size=541403418 index=ce6e4c88b19f9923"
        )
        try manifest.validate()
    }

    func testUnsupportedSchemaVersionFails() {
        var manifest = InstalledGameManifest(
            game: GameRecord(titleID: "", name: "Test", version: "", buildID: "", files: [], notes: []),
            modules: [InstalledGameManifest.Module(name: "rtld", buildID: "00000000000000000000000000000001")],
            gateCount: 0,
            codeSHA256: String(repeating: "a", count: 64),
            gateSHA256: String(repeating: "b", count: 64),
            romFSIdentity: "DMROMFSID1 title=- version=- build=- size=32 index=0000000000000000"
        )
        manifest.schemaVersion = 2
        XCTAssertThrowsError(try manifest.validate()) { error in
            guard case InstalledGameManifest.Failure.unsupportedSchema(let version) = error else {
                return XCTFail("Expected unsupportedSchema, got \(error)")
            }
            XCTAssertEqual(version, 2)
        }
    }

    func testEmptyNameFails() {
        var manifest = InstalledGameManifest(
            game: GameRecord(titleID: "", name: "", version: "", buildID: "", files: [], notes: []),
            modules: [InstalledGameManifest.Module(name: "rtld", buildID: "00000000000000000000000000000001")],
            gateCount: 0,
            codeSHA256: String(repeating: "a", count: 64),
            gateSHA256: String(repeating: "b", count: 64),
            romFSIdentity: "DMROMFSID1 title=- version=- build=- size=32 index=0000000000000000"
        )
        XCTAssertThrowsError(try manifest.validate()) { error in
            guard case InstalledGameManifest.Failure.invalid(let reason) = error else {
                return XCTFail("Expected invalid, got \(error)")
            }
            XCTAssertTrue(reason.contains("game name is empty"))
        }
    }

    func testInvalidTitleIDFails() {
        var manifest = InstalledGameManifest(
            game: GameRecord(titleID: "INVALID", name: "Test", version: "", buildID: "", files: [], notes: []),
            modules: [InstalledGameManifest.Module(name: "rtld", buildID: "00000000000000000000000000000001")],
            gateCount: 0,
            codeSHA256: String(repeating: "a", count: 64),
            gateSHA256: String(repeating: "b", count: 64),
            romFSIdentity: "DMROMFSID1 title=- version=- build=- size=32 index=0000000000000000"
        )
        XCTAssertThrowsError(try manifest.validate())
    }

    func testInvalidBuildIDFails() {
        var manifest = InstalledGameManifest(
            game: GameRecord(titleID: "0100F2B023A26000", name: "Test", version: "", buildID: "short", files: [], notes: []),
            modules: [InstalledGameManifest.Module(name: "rtld", buildID: "00000000000000000000000000000001")],
            gateCount: 0,
            codeSHA256: String(repeating: "a", count: 64),
            gateSHA256: String(repeating: "b", count: 64),
            romFSIdentity: "DMROMFSID1 title=0100F2B023A26000 version=- build=- size=32 index=0000000000000000"
        )
        XCTAssertThrowsError(try manifest.validate())
    }

    func testEmptyModuleListFails() {
        var manifest = InstalledGameManifest(
            game: GameRecord(titleID: "", name: "Test", version: "", buildID: "", files: [], notes: []),
            modules: [],
            gateCount: 0,
            codeSHA256: String(repeating: "a", count: 64),
            gateSHA256: String(repeating: "b", count: 64),
            romFSIdentity: "DMROMFSID1 title=- version=- build=- size=32 index=0000000000000000"
        )
        XCTAssertThrowsError(try manifest.validate()) { error in
            guard case InstalledGameManifest.Failure.invalid(let reason) = error else {
                return XCTFail("Expected invalid, got \(error)")
            }
            XCTAssertTrue(reason.contains("module list must contain 1 to 64 modules"))
        }
    }

    func testDuplicateModuleNamesFail() {
        var manifest = InstalledGameManifest(
            game: GameRecord(titleID: "", name: "Test", version: "", buildID: "", files: [], notes: []),
            modules: [
                InstalledGameManifest.Module(name: "rtld", buildID: "00000000000000000000000000000001"),
                InstalledGameManifest.Module(name: "RTLD", buildID: "00000000000000000000000000000002")
            ],
            gateCount: 0,
            codeSHA256: String(repeating: "a", count: 64),
            gateSHA256: String(repeating: "b", count: 64),
            romFSIdentity: "DMROMFSID1 title=- version=- build=- size=32 index=0000000000000000"
        )
        XCTAssertThrowsError(try manifest.validate()) { error in
            guard case InstalledGameManifest.Failure.invalid(let reason) = error else {
                return XCTFail("Expected invalid, got \(error)")
            }
            XCTAssertTrue(reason.contains("duplicate name"))
        }
    }

    func testInvalidModuleNameCharactersFail() {
        var manifest = InstalledGameManifest(
            game: GameRecord(titleID: "", name: "Test", version: "", buildID: "", files: [], notes: []),
            modules: [InstalledGameManifest.Module(name: "bad name!", buildID: "00000000000000000000000000000001")],
            gateCount: 0,
            codeSHA256: String(repeating: "a", count: 64),
            gateSHA256: String(repeating: "b", count: 64),
            romFSIdentity: "DMROMFSID1 title=- version=- build=- size=32 index=0000000000000000"
        )
        XCTAssertThrowsError(try manifest.validate())
    }

    func testZeroModuleBuildIDFails() {
        var manifest = InstalledGameManifest(
            game: GameRecord(titleID: "", name: "Test", version: "", buildID: "", files: [], notes: []),
            modules: [InstalledGameManifest.Module(name: "rtld", buildID: "00000000000000000000000000000000")],
            gateCount: 0,
            codeSHA256: String(repeating: "a", count: 64),
            gateSHA256: String(repeating: "b", count: 64),
            romFSIdentity: "DMROMFSID1 title=- version=- build=- size=32 index=0000000000000000"
        )
        XCTAssertThrowsError(try manifest.validate()) { error in
            guard case InstalledGameManifest.Failure.invalid(let reason) = error else {
                return XCTFail("Expected invalid, got \(error)")
            }
            XCTAssertTrue(reason.contains("non-zero 32-character hexadecimal build ID"))
        }
    }

    func testInvalidCodeHashFails() {
        var manifest = InstalledGameManifest(
            game: GameRecord(titleID: "", name: "Test", version: "", buildID: "", files: [], notes: []),
            modules: [InstalledGameManifest.Module(name: "rtld", buildID: "00000000000000000000000000000001")],
            gateCount: 0,
            codeSHA256: "not-a-valid-hash",
            gateSHA256: String(repeating: "b", count: 64),
            romFSIdentity: "DMROMFSID1 title=- version=- build=- size=32 index=0000000000000000"
        )
        XCTAssertThrowsError(try manifest.validate()) { error in
            guard case InstalledGameManifest.Failure.invalid(let reason) = error else {
                return XCTFail("Expected invalid, got \(error)")
            }
            XCTAssertTrue(reason.contains("SHA-256 hashes"))
        }
    }

    func testInvalidRomFSIdentityFails() {
        var manifest = InstalledGameManifest(
            game: GameRecord(titleID: "", name: "Test", version: "", buildID: "", files: [], notes: []),
            modules: [InstalledGameManifest.Module(name: "rtld", buildID: "00000000000000000000000000000001")],
            gateCount: 0,
            codeSHA256: String(repeating: "a", count: 64),
            gateSHA256: String(repeating: "b", count: 64),
            romFSIdentity: "not-a-valid-identity-line"
        )
        XCTAssertThrowsError(try manifest.validate()) { error in
            guard case InstalledGameManifest.Failure.invalid(let reason) = error else {
                return XCTFail("Expected invalid, got \(error)")
            }
            XCTAssertTrue(reason.contains("RomFS identity cannot be parsed"))
        }
    }

    func testRomFSIdentityMetadataMismatchFails() {
        var manifest = InstalledGameManifest(
            game: GameRecord(titleID: "0100F2B023A26000", name: "Test", version: "1.0.0", buildID: "00112233445566778899aabbccddeeff", files: [], notes: []),
            modules: [InstalledGameManifest.Module(name: "rtld", buildID: "00000000000000000000000000000001")],
            gateCount: 0,
            codeSHA256: String(repeating: "a", count: 64),
            gateSHA256: String(repeating: "b", count: 64),
            romFSIdentity: "DMROMFSID1 title=DIFFERENT version=- build=- size=32 index=0000000000000000"
        )
        XCTAssertThrowsError(try manifest.validate()) { error in
            guard case InstalledGameManifest.Failure.invalid(let reason) = error else {
                return XCTFail("Expected invalid, got \(error)")
            }
            XCTAssertTrue(reason.contains("RomFS identity metadata does not match"))
        }
    }

    func testLoadReturnsNilWhenManifestAbsent() {
        let url = URL(fileURLWithPath: "/nonexistent/bundle")
        XCTAssertNil(try InstalledGameManifest.load(from: url))
    }

    func testImageMatchesUsesRomFSIdentity() throws {
        // Create a temporary RomFS image with a known identity
        let tempDir = FileManager.default.temporaryDirectory
        let imageURL = tempDir.appendingPathComponent("test-romfs.img")
        defer { try? FileManager.default.removeItem(at: imageURL) }

        // Write a minimal valid DMROMFS1 image: 32-byte header with magic,
        // indexOffset=32 (index starts right after header), indexSize=0 (empty index).
        var header = Data(count: 32)
        header[0..<8] = Data("DMROMFS1".utf8)
        var indexOffset = UInt64(32).littleEndian
        header[8..<16] = Data(bytes: &indexOffset, count: 8)
        var indexSize = UInt64(0).littleEndian
        header[16..<24] = Data(bytes: &indexSize, count: 8)
        try header.write(to: imageURL)

        // The identity line for this image
        let identity = try GameDataArchive.identityLine(of: imageURL)

        // imageMatches should return true when comparing against itself
        XCTAssertTrue(try InstalledGameManifest.imageMatches(imageURL, expectedIdentity: identity))

        // imageMatches should return false when comparing against a different identity
        let differentIdentity = "DMROMFSID1 title=- version=- build=- size=999 index=0000000000000999"
        XCTAssertFalse(try InstalledGameManifest.imageMatches(imageURL, expectedIdentity: differentIdentity))
    }

    func testImageMatchesDifferentSizeFails() throws {
        let tempDir = FileManager.default.temporaryDirectory
        let imageURL = tempDir.appendingPathComponent("test-romfs-size.img")
        defer { try? FileManager.default.removeItem(at: imageURL) }

        var header = Data(count: 32)
        header[0..<8] = Data("DMROMFS1".utf8)
        var indexOffset = UInt64(32).littleEndian
        header[8..<16] = Data(bytes: &indexOffset, count: 8)
        var indexSize = UInt64(0).littleEndian
        header[16..<24] = Data(bytes: &indexSize, count: 8)
        try header.write(to: imageURL)

        let identity = try GameDataArchive.identityLine(of: imageURL)

        // Same image, but identity claims a different size → must fail
        // identityLine returns "DMROMFSID1 size=32 index=<hash>"
        // Replace the size field with a different value
        let wrongSize = identity.replacingOccurrences(of: "size=32", with: "size=999")
        XCTAssertFalse(try InstalledGameManifest.imageMatches(imageURL, expectedIdentity: wrongSize))
    }

    func testImageMatchesDifferentIndexFails() throws {
        let tempDir = FileManager.default.temporaryDirectory
        let imageURL = tempDir.appendingPathComponent("test-romfs-index.img")
        defer { try? FileManager.default.removeItem(at: imageURL) }

        var header = Data(count: 32)
        header[0..<8] = Data("DMROMFS1".utf8)
        var indexOffset = UInt64(32).littleEndian
        header[8..<16] = Data(bytes: &indexOffset, count: 8)
        var indexSize = UInt64(0).littleEndian
        header[16..<24] = Data(bytes: &indexSize, count: 8)
        try header.write(to: imageURL)

        let identity = try GameDataArchive.identityLine(of: imageURL)

        // Same image, but identity claims a different index hash → must fail
        let wrongIndex = "DMROMFSID1 title=- version=- build=- size=32 index=0000000000000999"
        XCTAssertFalse(try InstalledGameManifest.imageMatches(imageURL, expectedIdentity: wrongIndex))
    }

    func testImageMatchesDifferentTitleButSameSizeIndexSucceeds() throws {
        let tempDir = FileManager.default.temporaryDirectory
        let imageURL = tempDir.appendingPathComponent("test-romfs-title.img")
        defer { try? FileManager.default.removeItem(at: imageURL) }

        var header = Data(count: 32)
        header[0..<8] = Data("DMROMFS1".utf8)
        var indexOffset = UInt64(32).littleEndian
        header[8..<16] = Data(bytes: &indexOffset, count: 8)
        var indexSize = UInt64(0).littleEndian
        header[16..<24] = Data(bytes: &indexSize, count: 8)
        try header.write(to: imageURL)

        let identity = try GameDataArchive.identityLine(of: imageURL)

        // imageMatches uses RomFSIdentity.same(), which compares only size and index,
        // not title/version/build. A different title with the same size/index matches.
        let differentTitle = "DMROMFSID1 title=0100F2B023A26000 version=9.9.9 build=deadbeefdeadbeefdeadbeefdeadbeef " + identity.drop(while: { $0 != " " }).dropFirst()
        XCTAssertTrue(try InstalledGameManifest.imageMatches(imageURL, expectedIdentity: String(differentTitle)))
    }

    func testImageMatchesMissingImageThrows() throws {
        let url = URL(fileURLWithPath: "/nonexistent/romfs.img")
        XCTAssertThrowsError(try InstalledGameManifest.imageMatches(url, expectedIdentity: "DMROMFSID1 title=- version=- build=- size=32 index=0000000000000000")) { error in
            guard case InstalledGameManifest.Failure.invalid = error else {
                return XCTFail("Expected invalid, got \(error)")
            }
        }
    }

    func testDataStatusNotImportedWhenMissing() {
        let url = URL(fileURLWithPath: "/nonexistent/romfs.img")
        XCTAssertEqual(InstalledGameManifest.dataStatus(at: url, expectedIdentity: "DMROMFSID1 title=- version=- build=- size=32 index=0000000000000000"), .notImported)
    }
}
