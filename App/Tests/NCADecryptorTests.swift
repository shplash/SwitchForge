import XCTest
import CryptoKit

/// Tests for the NCA reader, driven by synthetic content only.
///
/// No game data is used or needed: `SyntheticPackage` builds an NCA encrypted with
/// the same primitives the reader decrypts with, so a passing test means the
/// reader reproduced known plaintext — not that it returned without crashing.
final class NCADecryptorTests: XCTestCase {

    private var directory: URL!

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("SwitchForgeTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    private let exeFSFiles: [(name: String, bytes: [UInt8])] = [
        ("main", (0..<0x300).map { UInt8($0 & 0xFF) }),
        ("main.npdm", (0..<0x120).map { UInt8(0x80 &+ ($0 & 0x3F)) }),
        ("rtld", (0..<0x40).map { _ in 0xAB })
    ]

    // MARK: - The header

    func testValidHeaderParsesAndNamesTheProgram() throws {
        let built = try SyntheticPackage.build(files: exeFSFiles)
        let url = try built.write(to: directory)
        let reader = try FileRangeReader(url: url)
        defer { reader.close() }

        let header = try NCAHeader.read(reader: reader, offset: built.ncaOffsetInNSP, headerKey: built.headerKey)

        XCTAssertEqual(header.magic, "NCA3")
        XCTAssertEqual(header.contentType, .program)
        XCTAssertEqual(header.programId, 0x0100_0000_0000_0001)
        XCTAssertFalse(header.hasRightsId)
        XCTAssertEqual(header.masterKeyRevision, 0)
        XCTAssertEqual(header.contentSize, UInt64(built.nca.count))
        XCTAssertEqual(header.enabledSections.count, 1)
        // Section offsets are absolute in the file, so they include where the NCA
        // sits inside the container.
        XCTAssertEqual(header.baseOffset, built.ncaOffsetInNSP)
        XCTAssertEqual(
            header.enabledSections[0].offset,
            built.ncaOffsetInNSP + UInt64(built.sectionOffset)
        )
        XCTAssertEqual(Int(header.enabledSections[0].length), built.sectionCiphertext.count)
    }

    func testHeaderWithTheWrongKeyIsRejectedRatherThanGuessed() throws {
        let built = try SyntheticPackage.build(files: exeFSFiles)
        let url = try built.write(to: directory)
        let reader = try FileRangeReader(url: url)
        defer { reader.close() }

        let wrongKey = [UInt8](repeating: 0x99, count: 32)
        XCTAssertThrowsError(try NCAHeader.read(reader: reader, offset: 0, headerKey: wrongKey)) { error in
            guard case NCAHeader.Error.notAnNCA = error else {
                return XCTFail("expected notAnNCA, got \(error)")
            }
        }
    }

    func testTruncatedFileIsRejected() throws {
        let built = try SyntheticPackage.build(files: exeFSFiles)
        // A raw NCA, not a container, so its header really is at offset 0.
        let url = directory.appendingPathComponent("short.nca")
        try Data(built.nca.prefix(0x500)).write(to: url)
        let reader = try FileRangeReader(url: url)
        defer { reader.close() }

        XCTAssertThrowsError(try NCAHeader.read(reader: reader, offset: 0, headerKey: built.headerKey)) { error in
            guard case NCAHeader.Error.tooShort = error else {
                return XCTFail("expected tooShort, got \(error)")
            }
        }
    }

    /// The field that selects the key revision is KeyGenerationOld (0x206), not
    /// SignatureKeyGeneration (0x221). An earlier version used the latter, which
    /// would have selected a wrong titlekek on 9.0.0+ content.
    func testMasterKeyRevisionFollowsKeyGenerationOldNotSignatureKeyGeneration() {
        func header(old: UInt8, new: UInt8, signature: UInt8) -> NCAHeader {
            NCAHeader(
                magic: "NCA3", distributionType: 0, contentType: .program,
                keyGenerationOld: old, keyAreaEncryptionKeyIndex: 0, contentSize: 0,
                programId: 0, contentIndex: 0, keyGeneration: new, signatureKeyGeneration: signature,
                rightsId: [UInt8](repeating: 0, count: 16),
                sectionStartOffsets: [], baseOffset: 0, raw: []
            )
        }
        // KeyGeneration is always MasterKeyVersion + 1 (switchbrew), so a header
        // whose two crypto fields say 0x0C and 0x0D needs revision 0x0C.
        XCTAssertEqual(header(old: 0x0C, new: 0x0D, signature: 0x03).masterKeyRevision, 0x0C)
        // Both fields 0 or 1 mean revision 0, never negative.
        XCTAssertEqual(header(old: 0, new: 1, signature: 0).masterKeyRevision, 0)
        // The larger of the two crypto fields wins, as hactool does it.
        XCTAssertEqual(header(old: 0x10, new: 0x0E, signature: 0).masterKeyRevision, 0x0F)
    }

    // MARK: - Keys and the key area

    func testKeyAreaDecryptsToFourEntriesWithTheSectionKeyInTheRightSlot() throws {
        let built = try SyntheticPackage.build(files: exeFSFiles, mode: .standardXTS)
        let url = try built.write(to: directory)
        let reader = try FileRangeReader(url: url)
        defer { reader.close() }

        let header = try NCAHeader.read(reader: reader, offset: built.ncaOffsetInNSP, headerKey: built.headerKey)
        let area = try NCADecryptor.keyArea(header: header, decryptingWith: built.areaKey)

        XCTAssertEqual(area.count, 0x40)
        // An XTS section key is entries 0 and 1.
        XCTAssertEqual(Array(area[0..<0x20]), built.sectionKey)
        // Entry 2 is a different key: reading the wrong slot would not work.
        XCTAssertNotEqual(Array(area[0x20..<0x30]), Array(built.sectionKey.prefix(16)))
    }

    func testCandidatesNameKeysButNeverValues() throws {
        let built = try SyntheticPackage.build(files: exeFSFiles, mode: .standardXTS)
        let url = try built.write(to: directory)
        let reader = try FileRangeReader(url: url)
        defer { reader.close() }

        let header = try NCAHeader.read(reader: reader, offset: built.ncaOffsetInNSP, headerKey: built.headerKey)
        let sectionHeader = NCADecryptor.sectionHeader(decryptedHeader: header.raw, index: 0)
        let candidates = NCADecryptor.sectionKeyCandidates(
            header: header, section: sectionHeader, ticket: nil, keys: try built.keySet()
        )

        XCTAssertFalse(candidates.isEmpty)
        let hex = SyntheticPackage.hex(built.sectionKey)
        for candidate in candidates {
            XCTAssertFalse(candidate.label.contains(hex), "a label leaked a key value")
            XCTAssertFalse(candidate.label.contains("202122"), "a label leaked key bytes as hex")
        }
        XCTAssertTrue(candidates.contains { $0.label.contains("key_area_key_application_00") })
    }

    func testMissingKeyAreaKeyIsReportedRatherThanFallenBackOn() throws {
        let built = try SyntheticPackage.build(files: exeFSFiles, mode: .standardXTS)
        let url = try built.write(to: directory)
        let reader = try FileRangeReader(url: url)
        defer { reader.close() }

        let header = try NCAHeader.read(reader: reader, offset: built.ncaOffsetInNSP, headerKey: built.headerKey)
        let sectionHeader = NCADecryptor.sectionHeader(decryptedHeader: header.raw, index: 0)
        let keys = try built.keySet(omitting: ["key_area_key_application_00"])
        let candidates = NCADecryptor.sectionKeyCandidates(
            header: header, section: sectionHeader, ticket: nil, keys: keys
        )

        // Without the key area key there is no way to derive the section key, and
        // the reader says so instead of offering a guess that might be wrong.
        XCTAssertTrue(candidates.isEmpty)
    }

    // MARK: - AES-XTS

    /// A round trip through this file's own encryptor proves the plumbing, not the
    /// cipher: two mutually wrong functions pass it. The independent check is
    /// `AESXTSKnownAnswerTests`, which uses published vectors. This one still has a
    /// job: it shows the tweak depends on the absolute data unit, so a section read
    /// from the wrong offset cannot silently decrypt.
    func testXTSRoundTripsAndDependsOnTheStartingSector() throws {
        let key = Array(0..<32).map { UInt8(0x20 &+ $0) }
        let plaintext = (0..<0x400).map { UInt8($0 & 0xFF) }

        let ciphertext = try AESXTS.encrypt(plaintext, key: key)
        XCTAssertNotEqual(ciphertext, plaintext)
        XCTAssertEqual(try AESXTS.decrypt(ciphertext, key: key), plaintext)

        // The same bytes decrypted as if they began one data unit later must not
        // reproduce the plaintext: the tweak is seeded from the data unit index.
        XCTAssertNotEqual(try AESXTS.decrypt(ciphertext, key: key, startSector: 1), plaintext)

        let wrongKey = [UInt8](repeating: 0x77, count: 32)
        XCTAssertNotEqual(try AESXTS.decrypt(ciphertext, key: wrongKey), plaintext)
    }

    func testXTSTweakAdvancesAtSectorBoundaries() throws {
        let key = Array(0..<32).map { UInt8(0x20 &+ $0) }
        // Two identical sectors: under XTS their ciphertexts must differ, because
        // the tweak depends on the sector number. Identical ciphertext would mean
        // the tweak is not advancing and this is not XTS at all.
        let sector = [UInt8](repeating: 0x5A, count: 0x200)
        let ciphertext = try AESXTS.encrypt(sector + sector, key: key)
        XCTAssertNotEqual(Array(ciphertext[0..<0x200]), Array(ciphertext[0x200..<0x400]))
    }

    // MARK: - AES-CTR

    func testCTRIsItsOwnInverseAndDependsOnTheCounter() throws {
        let key = Array(0..<16).map { UInt8(0x30 &+ $0) }
        let plaintext = (0..<0x300).map { UInt8($0 & 0xFF) }
        let counter = SyntheticPackage.ctrCounter(value: 0x0102_0304_0506_0708, offsetInNCA: 0xC00)

        let ciphertext = try AESCTR.decrypt(plaintext, key: key, counter: counter)
        XCTAssertNotEqual(ciphertext, plaintext)
        XCTAssertEqual(try AESCTR.decrypt(ciphertext, key: key, counter: counter), plaintext)

        // A counter off by one block is the classic bug; it must not decrypt.
        var wrong = counter
        wrong[15] = wrong[15] &+ 1
        XCTAssertNotEqual(try AESCTR.decrypt(ciphertext, key: key, counter: wrong), plaintext)
    }

    func testCTRCarriesAcrossTheCounterBytes() throws {
        // A counter that ends in 0xFF must carry into the next byte, not wrap to 0.
        let key = [UInt8](repeating: 0x11, count: 16)
        var counter = [UInt8](repeating: 0, count: 16)
        counter[15] = 0xFF
        let data = [UInt8](repeating: 0, count: 32)
        let first = try AESCTR.decrypt(data, key: key, counter: counter)

        // The second block's keystream is the encryption of the incremented
        // counter. Compare against doing it explicitly.
        var incremented = counter
        incremented[14] = 0x01
        incremented[15] = 0x00
        let expected = try AESXTS.ECB.encryptBlock(incremented, key: key)
        XCTAssertEqual(Array(first[16..<32]), expected)
    }

    // MARK: - Decrypting a section

    func testStandardXTSectionDecryptsAndVerifies() throws {
        let built = try SyntheticPackage.build(files: exeFSFiles, mode: .standardXTS)
        let decrypted = try decrypt(built)

        XCTAssertTrue(decrypted.keyLabel.contains("XTS"))
        XCTAssertTrue(decrypted.cipher.contains("AES-XTS"))
        // The PFS0 is at its declared offset, not at the start of the section: the
        // section begins with the hash table.
        let start = built.pfs0Offset
        XCTAssertEqual(Array(decrypted.bytes[start..<(start + 4)]), Array("PFS0".utf8))
        XCTAssertNotEqual(Array(decrypted.bytes[0..<4]), Array("PFS0".utf8))
    }

    func testStandardCTRSectionDecryptsAndVerifies() throws {
        let built = try SyntheticPackage.build(files: exeFSFiles, mode: .standardCTR)
        let decrypted = try decrypt(built)

        XCTAssertTrue(decrypted.cipher.contains("AES-CTR"))
        XCTAssertEqual(Array(decrypted.bytes[built.pfs0Offset..<(built.pfs0Offset + 4)]), Array("PFS0".utf8))
    }

    /// A rights-ID NCA whose key area holds a decoy: only the ticket's title key
    /// can open it. This is the path a downloaded NSP actually uses.
    func testRightsIDNCADecryptsOnlyThroughTheTicket() throws {
        let built = try SyntheticPackage.build(files: exeFSFiles, mode: .rightsIDCTR)
        let url = try built.write(to: directory)
        let keys = try built.keySet()

        let scan = try PackageScanner.scan(url: url, keys: keys)
        let member = try XCTUnwrap(scan.programNCA)
        let header = try XCTUnwrap(member.header)
        XCTAssertTrue(header.hasRightsId)
        XCTAssertEqual(scan.ticketFiles.count, 1)

        let reader = try FileRangeReader(url: url)
        defer { reader.close() }
        let ticketFile = try XCTUnwrap(scan.ticketFiles.first)
        let ticketBytes = try reader.read(ticketFile.absoluteOffset, Int(ticketFile.size))
        let ticket = try NCADecryptor.ticket(from: ticketBytes, expectedRightsID: header.rightsId)
        XCTAssertEqual(ticket.masterKeyRevision, 0)

        let sectionHeader = NCADecryptor.sectionHeader(decryptedHeader: header.raw, index: 0)
        let candidates = NCADecryptor.sectionKeyCandidates(
            header: header, section: sectionHeader, ticket: ticket, keys: keys
        )
        let section = try XCTUnwrap(header.enabledSections.first { $0.index == 0 })
        let decrypted = try NCADecryptor.decryptSection(
            reader: reader, section: section, sectionHeader: sectionHeader,
            candidates: candidates, limit: 1 << 24, ncaBaseOffset: header.baseOffset
        )

        XCTAssertTrue(decrypted.keyLabel.contains("title key"))
        XCTAssertEqual(Array(decrypted.bytes[built.pfs0Offset..<(built.pfs0Offset + 4)]), Array("PFS0".utf8))
    }

    func testRightsIDNCAWithoutATicketIsReportedAsSuch() throws {
        let built = try SyntheticPackage.build(
            files: exeFSFiles, mode: .rightsIDCTR, includeTicket: false
        )
        let url = try built.write(to: directory)
        let keys = try built.keySet()
        let scan = try PackageScanner.scan(url: url, keys: keys)
        let header = try XCTUnwrap(scan.programNCA?.header)

        XCTAssertTrue(header.hasRightsId)
        XCTAssertTrue(scan.ticketFiles.isEmpty)
        // Nothing can match the rights ID, so the lookup says so by name.
        XCTAssertThrowsError(try NCADecryptor.ticket(
            from: [UInt8](repeating: 0, count: 0x400), expectedRightsID: header.rightsId
        )) { error in
            guard case NCADecryptor.Error.noTicket = error else {
                return XCTFail("expected noTicket, got \(error)")
            }
        }
    }

    func testWrongKeyAreaKeyFailsTheHashCheckAndWritesNothing() throws {
        let built = try SyntheticPackage.build(files: exeFSFiles, mode: .standardXTS)
        let url = try built.write(to: directory)
        let reader = try FileRangeReader(url: url)
        defer { reader.close() }

        let header = try NCAHeader.read(reader: reader, offset: built.ncaOffsetInNSP, headerKey: built.headerKey)
        let section = try XCTUnwrap(header.enabledSections.first { $0.index == 0 })
        let sectionHeader = NCADecryptor.sectionHeader(decryptedHeader: header.raw, index: 0)

        // A key of the right shape but the wrong bytes: the mistake a wrong but
        // well-formed prod.keys makes.
        let wrongKey = [UInt8](repeating: 0x42, count: 32)
        XCTAssertThrowsError(try NCADecryptor.decryptSection(
            reader: reader, section: section, sectionHeader: sectionHeader,
            candidates: [NCADecryptor.KeyCandidate(label: "a wrong key", key: wrongKey)],
            limit: 1 << 24, ncaBaseOffset: header.baseOffset
        )) { error in
            guard case NCADecryptor.Error.noCandidateVerified = error else {
                return XCTFail("expected noCandidateVerified, got \(error)")
            }
        }
    }

    func testCorruptedCiphertextIsRejected() throws {
        let built = try SyntheticPackage.build(
            files: exeFSFiles, mode: .standardXTS, corruptCiphertextByteAt: 0x20
        )
        XCTAssertThrowsError(try decrypt(built)) { error in
            guard case NCADecryptor.Error.noCandidateVerified = error else {
                return XCTFail("expected noCandidateVerified, got \(error)")
            }
        }
    }

    func testSectionLargerThanTheLimitIsRefusedRatherThanAllocated() throws {
        let built = try SyntheticPackage.build(files: exeFSFiles, mode: .standardXTS)
        let url = try built.write(to: directory)
        let reader = try FileRangeReader(url: url)
        defer { reader.close() }

        let header = try NCAHeader.read(reader: reader, offset: built.ncaOffsetInNSP, headerKey: built.headerKey)
        let section = try XCTUnwrap(header.enabledSections.first { $0.index == 0 })
        let sectionHeader = NCADecryptor.sectionHeader(decryptedHeader: header.raw, index: 0)

        XCTAssertThrowsError(try NCADecryptor.decryptSection(
            reader: reader, section: section, sectionHeader: sectionHeader,
            candidates: [], limit: 16, ncaBaseOffset: header.baseOffset
        )) { error in
            guard case NCADecryptor.Error.sectionTooLarge = error else {
                return XCTFail("expected sectionTooLarge, got \(error)")
            }
        }
    }

    // MARK: - Verifying what the section holds

    func testVerifyPFS0AcceptsIntactContentAndReportsEveryBlock() throws {
        let built = try SyntheticPackage.build(files: exeFSFiles, mode: .standardXTS)
        let decrypted = try decrypt(built)

        let verified = try NCADecryptor.verifyPFS0(in: decrypted)

        XCTAssertEqual(verified.container.entries.count, exeFSFiles.count)
        XCTAssertEqual(verified.dataOffset, built.pfs0Offset)
        XCTAssertEqual(verified.blockSize, built.blockSize)
        XCTAssertEqual(verified.blocksVerified, (built.pfs0Size + built.blockSize - 1) / built.blockSize)
        XCTAssertEqual(verified.bytesVerified, built.pfs0Size)
        // The entries come back with the names and sizes that went in.
        let names = verified.container.entries.map { $0.name }
        XCTAssertEqual(names.sorted(), exeFSFiles.map { $0.name }.sorted())
    }

    func testWrongMasterHashIsRejected() throws {
        let built = try SyntheticPackage.build(
            files: exeFSFiles, mode: .standardXTS, corruptMasterHash: true
        )
        // With a wrong master hash no candidate can verify, so decryption itself
        // refuses. That is the intended behaviour: unproven is not decrypted.
        XCTAssertThrowsError(try decrypt(built)) { error in
            guard case NCADecryptor.Error.noCandidateVerified = error else {
                return XCTFail("expected noCandidateVerified, got \(error)")
            }
        }
    }

    func testCorruptedHashTableIsRejectedByTheMasterHash() throws {
        let built = try SyntheticPackage.build(files: exeFSFiles, mode: .standardXTS)
        var decrypted = try decrypt(built)
        // Damage the hash table itself, leaving the master hash as it was.
        decrypted.bytes[built.hashTableOffset + 5] ^= 0xFF

        XCTAssertThrowsError(try NCADecryptor.verifyPFS0(in: decrypted)) { error in
            guard case NCADecryptor.Error.masterHashMismatch = error else {
                return XCTFail("expected masterHashMismatch, got \(error)")
            }
        }
    }

    /// The distinction this stage exists to make: the master hash covers the hash
    /// table, not the files. Damaged data with an intact hash table passes the
    /// master hash and is caught only by the per-block check.
    func testCorruptedDataBlockIsCaughtOnlyByTheBlockHashes() throws {
        let built = try SyntheticPackage.build(
            files: exeFSFiles, mode: .standardXTS, corruptLastDataByte: true
        )
        // Decryption succeeds: the hash table is intact, so the master hash matches.
        let decrypted = try decrypt(built)

        // The damage is in the data, which only the per-block hashes cover.
        XCTAssertThrowsError(try NCADecryptor.verifyPFS0(in: decrypted)) { error in
            guard case NCADecryptor.Error.blockHashMismatch = error else {
                return XCTFail("expected blockHashMismatch, got \(error)")
            }
        }
    }

    func testTruncatedHashTableIsRejected() throws {
        // Room for one hash only, with the data needing several blocks. The master
        // hash still matches, because the fixture hashes the short table it wrote:
        // only the block-count check can catch this.
        let built = try SyntheticPackage.build(
            files: exeFSFiles, mode: .standardXTS, hashTableSizeOverride: 0x20
        )
        let decrypted = try decrypt(built)
        XCTAssertThrowsError(try NCADecryptor.verifyPFS0(in: decrypted)) { error in
            guard case NCADecryptor.Error.notAPFS0 = error else {
                return XCTFail("expected notAPFS0, got \(error)")
            }
        }
    }

    func testHashTableOutsideTheSectionIsRejectedWithoutOverflowing() throws {
        // A hash table placed at the top of the 64-bit range would wrap to a
        // valid-looking small range if the bounds check added naively.
        let built = try SyntheticPackage.build(files: exeFSFiles, mode: .standardXTS)
        var decrypted = try decrypt(built)
        decrypted.header.hashTableOffset = UInt64.max - 0x10
        decrypted.header.hashTableSize = 0x200

        XCTAssertThrowsError(try NCADecryptor.verifyPFS0(in: decrypted)) { error in
            guard case NCADecryptor.Error.notAPFS0 = error else {
                return XCTFail("expected notAPFS0, got \(error)")
            }
        }
    }

    func testSectionEndingPastTheFileIsRejected() throws {
        // A section entry that runs beyond the end of the file must be refused, not
        // read short and treated as if it were complete.
        let built = try SyntheticPackage.build(
            files: exeFSFiles, mode: .standardXTS, sectionEndOverride: 0x20
        )
        XCTAssertThrowsError(try decrypt(built)) { error in
            guard case NCADecryptor.Error.unsupported = error else {
                return XCTFail("expected unsupported, got \(error)")
            }
        }
    }

    func testUnsupportedHashTypeIsRefusedRatherThanTrusted() throws {
        // HashType 1 is "None": there is no hash to check, so nothing can be
        // proven, and the reader must say so instead of extracting anyway.
        let built = try SyntheticPackage.build(files: exeFSFiles, mode: .standardXTS, hashType: 1)
        XCTAssertThrowsError(try decrypt(built))
    }

    func testPartialFinalBlockIsHashedAtItsRealLength() throws {
        // A block size that does not divide the PFS0 evenly leaves a short last
        // block, which must be hashed over its real length rather than padded.
        let built = try SyntheticPackage.build(files: exeFSFiles, mode: .standardXTS, blockSize: 0x400)
        XCTAssertNotEqual(built.pfs0Size % 0x400, 0, "the final block has to be partial for this test to mean anything")

        let verified = try NCADecryptor.verifyPFS0(in: try decrypt(built))
        XCTAssertEqual(verified.blocksVerified, (built.pfs0Size + 0x3FF) / 0x400)
        XCTAssertEqual(verified.bytesVerified, built.pfs0Size)
    }

    func testEmptyPFS0IsRejected() throws {
        let built = try SyntheticPackage.build(files: [], mode: .standardXTS)
        let url = try built.write(to: directory)
        let keys = try built.keySet()
        let scan = try PackageScanner.scan(url: url, keys: keys)
        let header = try XCTUnwrap(scan.programNCA?.header)

        let reader = try FileRangeReader(url: url)
        defer { reader.close() }
        let section = try XCTUnwrap(header.enabledSections.first { $0.index == 0 })
        let sectionHeader = NCADecryptor.sectionHeader(decryptedHeader: header.raw, index: 0)
        let candidates = NCADecryptor.sectionKeyCandidates(
            header: header, section: sectionHeader, ticket: nil, keys: keys
        )
        let decrypted = try NCADecryptor.decryptSection(
            reader: reader, section: section, sectionHeader: sectionHeader,
            candidates: candidates, limit: 1 << 24, ncaBaseOffset: header.baseOffset
        )
        let verified = try NCADecryptor.verifyPFS0(in: decrypted)
        XCTAssertTrue(verified.container.entries.isEmpty)
    }

    // MARK: - Pinpointing the crypto chain

    /// Walks the chain one link at a time against the fixture's own values, so a
    /// failure names the link rather than only "the hash did not match".
    func testEachLinkOfTheChainMatchesTheFixture() throws {
        let built = try SyntheticPackage.build(files: exeFSFiles, mode: .standardXTS)
        let url = try built.write(to: directory)
        let reader = try FileRangeReader(url: url)
        defer { reader.close() }

        let header = try NCAHeader.read(reader: reader, offset: built.ncaOffsetInNSP, headerKey: built.headerKey)
        let fsHeader = NCADecryptor.sectionHeader(decryptedHeader: header.raw, index: 0)

        // 1. The FS header must describe the section the fixture wrote.
        XCTAssertEqual(fsHeader.fsType, 1, "fsType")
        XCTAssertEqual(fsHeader.hashType, 2, "hashType")
        XCTAssertEqual(fsHeader.hashTableOffset, UInt64(built.hashTableOffset), "hashTableOffset")
        XCTAssertEqual(fsHeader.hashTableSize, UInt64(built.hashTableSize), "hashTableSize")
        XCTAssertEqual(fsHeader.pfs0Offset, UInt64(built.pfs0Offset), "pfs0Offset")
        XCTAssertEqual(fsHeader.pfs0Size, UInt64(built.pfs0Size), "pfs0Size")
        XCTAssertEqual(fsHeader.blockSize, built.blockSize, "blockSize")

        // 2. The key area must yield the fixture's section key.
        let area = try NCADecryptor.keyArea(header: header, decryptingWith: built.areaKey)
        XCTAssertEqual(Array(area[0..<0x20]), built.sectionKey, "XTS key from the key area")

        // 3. AES-XTS must round-trip the fixture's section.
        let roundTripped = try AESXTS.decrypt(
            built.sectionCiphertext, key: built.sectionKey, startSector: 0
        )
        XCTAssertEqual(roundTripped, built.sectionPlaintext, "AES-XTS round trip of the section")

        // 4. And the master hash must be over the region the FS header names.
        let start = built.hashTableOffset
        let end = built.hashTableOffset + built.hashTableSize
        let region = Array(roundTripped[start..<end])
        XCTAssertEqual(
            Array(SHA256.hash(data: Data(region))), fsHeader.masterHash,
            "SHA-256 of the hash-table region"
        )
    }

    /// The same walk for a CTR section. Its counter counts 16-byte blocks from the
    /// start of the *NCA*, not of the section and not of the NSP that stores it, so
    /// it is the one arrangement that notices if the reader and the fixture disagree
    /// about where the NCA begins.
    func testEachLinkOfTheChainMatchesTheFixtureForCTR() throws {
        let built = try SyntheticPackage.build(files: exeFSFiles, mode: .standardCTR)
        let url = try built.write(to: directory)
        let reader = try FileRangeReader(url: url)
        defer { reader.close() }

        let header = try NCAHeader.read(reader: reader, offset: built.ncaOffsetInNSP, headerKey: built.headerKey)
        let section = try XCTUnwrap(header.enabledSections.first { $0.index == 0 })

        // The reader must agree with the fixture on where the section starts.
        XCTAssertEqual(section.offset, built.ncaOffsetInNSP + UInt64(built.sectionOffset), "absolute section offset")
        XCTAssertNotEqual(built.ncaOffsetInNSP, 0, "the NCA has to sit inside the NSP for this to mean anything")

        // And AES-CTR, keyed with the counter the NCA-relative offset implies, must
        // reproduce the fixture's plaintext.
        let counter = SyntheticPackage.ctrCounter(
            value: built.ctrValue, offsetInNCA: section.offset - header.baseOffset
        )
        let roundTripped = try AESCTR.decrypt(
            built.sectionCiphertext, key: built.sectionKey, counter: counter
        )
        XCTAssertEqual(roundTripped, built.sectionPlaintext, "AES-CTR round trip of the section")
    }

    // MARK: - Helpers

    /// Scans the fixture's NSP, then decrypts its Program NCA's section 0 through
    /// the same code the app uses.
    private func decrypt(_ built: SyntheticPackage.Built) throws -> NCADecryptor.DecryptedSection {
        let url = try built.write(to: directory)
        let keys = try built.keySet()
        let scan = try PackageScanner.scan(url: url, keys: keys)
        let member = try XCTUnwrap(scan.programNCA)
        let header = try XCTUnwrap(member.header)

        let reader = try FileRangeReader(url: url)
        defer { reader.close() }

        let section = try XCTUnwrap(header.enabledSections.first { $0.index == 0 })
        let sectionHeader = NCADecryptor.sectionHeader(decryptedHeader: header.raw, index: 0)
        let candidates = NCADecryptor.sectionKeyCandidates(
            header: header, section: sectionHeader, ticket: nil, keys: keys
        )
        return try NCADecryptor.decryptSection(
            reader: reader, section: section, sectionHeader: sectionHeader,
            candidates: candidates, limit: 1 << 24, ncaBaseOffset: header.baseOffset
        )
    }
}
