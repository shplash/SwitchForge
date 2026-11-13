import XCTest

/// Tests that the AES-CTR path agrees with hactool, using ground truth that does not
/// come from the code under test.
///
/// The bug these exist for: a section's counter must count from the section's place
/// **in its NCA**, but the reader was counting from its place in the NSP. The fixture
/// had been written with the same wrong number, so both sides agreed and every test
/// passed while a real NSP failed on a phone. A test that encrypts with the code it is
/// testing proves nothing, so here:
///
/// - `referenceCounter` is hactool's `nca_update_ctr`, transcribed independently from
///   the raw header bytes (`ctr[j] = section_ctr[7 - j]`, then `offset >> 4` written
///   big-endian into the low half). It shares no code with `SectionReader.ctrCounter`.
/// - Ciphertext is made one 16-byte block at a time with raw AES-ECB over that counter
///   and an XOR, never through `AESCTR`.
/// - `AESCTR` itself is pinned to NIST SP 800-38A F.5.1, whose values were published
///   long before this project.
final class CTRCounterTests: XCTestCase {

    private var directory: URL!

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("SwitchForgeCTR-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    // MARK: - Independent reference

    private func bytes(_ hex: String) -> [UInt8] {
        var out: [UInt8] = []
        var i = hex.startIndex
        while i < hex.endIndex {
            let next = hex.index(i, offsetBy: 2)
            out.append(UInt8(hex[i..<next], radix: 16)!)
            i = next
        }
        return out
    }

    /// hactool `nca_update_ctr`, from the 8 raw header bytes at FS header +0x140.
    private func referenceCounter(headerBytes: [UInt8], offsetInNCA: UInt64) -> [UInt8] {
        var ctr = [UInt8](repeating: 0, count: 16)
        for j in 0..<8 { ctr[j] = headerBytes[7 - j] }
        var block = offsetInNCA >> 4
        for j in 0..<8 {
            ctr[0xF - j] = UInt8(block & 0xFF)
            block >>= 8
        }
        return ctr
    }

    /// Encrypts `plain` (a whole number of blocks) as if it began `sectionOffsetInNCA`
    /// bytes into its NCA, with raw ECB and an XOR.
    private func referenceEncrypt(
        _ plain: [UInt8], key: [UInt8], headerBytes: [UInt8], sectionOffsetInNCA: UInt64
    ) throws -> [UInt8] {
        precondition(plain.count % 16 == 0)
        var out: [UInt8] = []
        for block in 0..<(plain.count / 16) {
            let counter = referenceCounter(
                headerBytes: headerBytes, offsetInNCA: sectionOffsetInNCA + UInt64(block * 16)
            )
            let stream = try AESXTS.ECB.encryptBlock(counter, key: key)
            for i in 0..<16 { out.append(plain[block * 16 + i] ^ stream[i]) }
        }
        return out
    }

    /// The `ctrValue` the app derives for a section, read from raw header bytes
    /// through the real FS-header parser, so the byte order is part of what is tested.
    private func ctrValue(fromHeaderBytes raw: [UInt8], sectionIndex: Int) -> UInt64 {
        var header = [UInt8](repeating: 0, count: 0xC00)
        SyntheticPackage.put(&header, 0x400 + sectionIndex * 0x200 + 0x140, raw)
        return NCADecryptor.sectionHeader(decryptedHeader: header, index: sectionIndex).ctrValue
    }

    // MARK: - AESCTR against NIST

    /// NIST SP 800-38A, F.5.1 (CTR-AES128.Encrypt). Block 2's counter ends `ff 00`, so
    /// the carry out of the last byte is part of the vector.
    func testAESCTRMatchesNISTSP80038A() throws {
        let key = bytes("2b7e151628aed2a6abf7158809cf4f3c")
        let counter = bytes("f0f1f2f3f4f5f6f7f8f9fafbfcfdfeff")
        let plain = bytes(
            "6bc1bee22e409f96e93d7e117393172a" + "ae2d8a571e03ac9c9eb76fac45af8e51"
                + "30c81c46a35ce411e5fbc1191a0a52ef" + "f69f2445df4f9b17ad2b417be66c3710"
        )
        let cipher = bytes(
            "874d6191b620e3261bef6864990db6ce" + "9806f66b7970fdff8617187bb9fffdff"
                + "5ae4df3edbd5d35e5b4f09020db03eab" + "1e031dda2fbe03d1792170a0f3009cee"
        )
        XCTAssertEqual(try AESCTR.decrypt(cipher, key: key, counter: counter), plain)
        XCTAssertEqual(try AESCTR.decrypt(plain, key: key, counter: counter), cipher)
        // A read that starts mid-stream is the same keystream: the third block alone,
        // with its own counter, must equal the third block of the whole.
        let third = bytes("f0f1f2f3f4f5f6f7f8f9fafbfcfdff01")
        XCTAssertEqual(
            try AESCTR.decrypt(Array(cipher[32..<48]), key: key, counter: third), Array(plain[32..<48])
        )
    }

    // MARK: - The counter

    func testCounterMatchesHactoolFromRawHeaderBytes() {
        let raw: [UInt8] = [0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08]
        let value = ctrValue(fromHeaderBytes: raw, sectionIndex: 0)
        for offset: UInt64 in [0, 0x10, 0x4000, 0x1C000, 0x20584000, 0xFFFF_FFFF_F0, UInt64.max & ~0xF] {
            XCTAssertEqual(
                SectionReader.ctrCounter(value: value, offsetInNCA: offset),
                referenceCounter(headerBytes: raw, offsetInNCA: offset),
                "offset 0x\(String(offset, radix: 16))"
            )
        }
        // The header's first byte lands in the counter's last high-half byte.
        XCTAssertEqual(
            Array(SectionReader.ctrCounter(value: value, offsetInNCA: 0)[0..<8]),
            [8, 7, 6, 5, 4, 3, 2, 1]
        )
    }

    /// The blocks the reported device failure used: the Program NCA's sections at
    /// 0x4000 and 0x20584000 inside the NCA, which the package stores at +0xB90.
    func testTheReportedDeviceOffsetsGiveDifferentCountersFromThePackageOffsets() {
        let raw: [UInt8] = [0xA1, 0xA2, 0xA3, 0xA4, 0xA5, 0xA6, 0xA7, 0xA8]
        for sectionInNCA: UInt64 in [0x4000, 0x20584000] {
            let right = referenceCounter(headerBytes: raw, offsetInNCA: sectionInNCA)
            let wrong = referenceCounter(headerBytes: raw, offsetInNCA: sectionInNCA + 0xB90)
            XCTAssertNotEqual(right, wrong)
            // The high halves agree; the low halves differ by 0xB90 / 16 = 0xB9 blocks.
            XCTAssertEqual(Array(right[0..<8]), Array(wrong[0..<8]))
            func low(_ counter: [UInt8]) -> UInt64 { counter[8..<16].reduce(0) { ($0 << 8) | UInt64($1) } }
            XCTAssertEqual(low(wrong) - low(right), 0xB9)
        }
    }

    // MARK: - SectionReader, across NCA positions

    private struct Case {
        var ncaBase: UInt64
        var sectionInNCA: UInt64
        var sectionIndex: Int
    }

    private func makeReader(_ c: Case, plain: [UInt8], key: [UInt8]) throws -> (FileRangeReader, SectionReader) {
        let raw = (0..<8).map { UInt8(0x10 * (c.sectionIndex + 1) + $0) }
        let cipher = try referenceEncrypt(plain, key: key, headerBytes: raw, sectionOffsetInNCA: c.sectionInNCA)
        let sectionOffset = c.ncaBase + c.sectionInNCA
        let url = directory.appendingPathComponent("ctr-\(UUID().uuidString).bin")
        try Data([UInt8](repeating: 0xAA, count: Int(sectionOffset)) + cipher).write(to: url)
        let reader = try FileRangeReader(url: url)
        let section = try SectionReader(
            reader: reader,
            sectionOffset: sectionOffset,
            sectionLength: UInt64(cipher.count),
            key: key,
            ctrValue: ctrValue(fromHeaderBytes: raw, sectionIndex: c.sectionIndex),
            encryptionType: 3,
            ncaBaseOffset: c.ncaBase
        )
        return (reader, section)
    }

    private var cases: [Case] {
        var out: [Case] = []
        // Zero, the report's own 0xB90, and a different non-zero position.
        for base: UInt64 in [0, 0xB90, 0x2A5F0] {
            out.append(Case(ncaBase: base, sectionInNCA: 0x4000, sectionIndex: 0))
            out.append(Case(ncaBase: base, sectionInNCA: 0x1C000, sectionIndex: 1))
        }
        return out
    }

    private let key = Array(0..<16).map { UInt8(0x55 &+ $0) }
    private let plain = (0..<0x800).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ ($0 >> 8)) }

    func testWholeSectionAtEveryNCAPosition() throws {
        for c in cases {
            let (reader, section) = try makeReader(c, plain: plain, key: key)
            defer { reader.close() }
            XCTAssertEqual(
                try section.read(offset: 0, length: plain.count), plain,
                "NCA at 0x\(String(c.ncaBase, radix: 16)), section \(c.sectionIndex)"
            )
        }
    }

    func testUnalignedReadsAndReadsCrossingBlockBoundaries() throws {
        let reads: [(UInt64, Int)] = [
            (0, 1), (1, 15), (15, 2), (16, 16), (0x1F, 0x21), (0x3F5, 0x1B), (0x7F0, 0x10), (0x7FB, 5)
        ]
        for c in cases {
            let (reader, section) = try makeReader(c, plain: plain, key: key)
            defer { reader.close() }
            for (offset, length) in reads {
                XCTAssertEqual(
                    try section.read(offset: offset, length: length),
                    Array(plain[Int(offset)..<(Int(offset) + length)]),
                    "NCA at 0x\(String(c.ncaBase, radix: 16)), offset 0x\(String(offset, radix: 16)), length \(length)"
                )
            }
        }
    }

    func testConsecutiveChunksAndRandomAccessAgree() throws {
        for c in cases {
            let (reader, section) = try makeReader(c, plain: plain, key: key)
            defer { reader.close() }

            // A large read split into awkward chunks, then stitched.
            var stitched: [UInt8] = []
            var at = 0
            while at < plain.count {
                let n = min(0x33, plain.count - at)
                stitched.append(contentsOf: try section.read(offset: UInt64(at), length: n))
                at += n
            }
            XCTAssertEqual(stitched, plain, "chunked, NCA at 0x\(String(c.ncaBase, radix: 16))")

            // Random access, from a fixed linear congruential sequence.
            var state: UInt64 = 0x1234_5678
            for _ in 0..<64 {
                state = state &* 6364136223846793005 &+ 1442695040888963407
                let offset = Int((state >> 33) % UInt64(plain.count))
                let length = min(1 + Int((state >> 20) % 0x90), plain.count - offset)
                XCTAssertEqual(
                    try section.read(offset: UInt64(offset), length: length),
                    Array(plain[offset..<(offset + length)]),
                    "random read at 0x\(String(offset, radix: 16))"
                )
            }
        }
    }

    /// The negative control: a reader told the wrong NCA base must not decrypt. Without
    /// it the tests above could pass for a reader that ignored the base entirely.
    func testAWrongNCABaseDoesNotDecrypt() throws {
        let c = Case(ncaBase: 0xB90, sectionInNCA: 0x4000, sectionIndex: 0)
        let (reader, honest) = try makeReader(c, plain: plain, key: key)
        defer { reader.close() }
        XCTAssertEqual(try honest.read(offset: 0, length: 0x40), Array(plain[0..<0x40]))

        let raw = (0..<8).map { UInt8(0x10 + $0) }
        let lying = try SectionReader(
            reader: reader,
            sectionOffset: c.ncaBase + c.sectionInNCA,
            sectionLength: UInt64(plain.count),
            key: key,
            ctrValue: ctrValue(fromHeaderBytes: raw, sectionIndex: 0),
            encryptionType: 3,
            ncaBaseOffset: 0   // the original bug: counting from the package
        )
        XCTAssertNotEqual(try lying.read(offset: 0, length: 0x40), Array(plain[0..<0x40]))
    }

    // MARK: - Geometry is refused, never corrected

    func testASectionBeforeItsNCAIsRefused() throws {
        let url = directory.appendingPathComponent("tiny.bin")
        try Data([UInt8](repeating: 0, count: 0x400)).write(to: url)
        let reader = try FileRangeReader(url: url)
        defer { reader.close() }

        XCTAssertThrowsError(try SectionReader(
            reader: reader, sectionOffset: 0x100, sectionLength: 0x100, key: key,
            ctrValue: 0, encryptionType: 3, ncaBaseOffset: 0x200
        )) { error in
            guard case SectionReader.Error.badGeometry = error else {
                return XCTFail("expected badGeometry, got \(error)")
            }
        }

        XCTAssertThrowsError(try NCADecryptor.decryptSection(
            reader: reader,
            section: (index: 0, offset: 0x100, length: 0x200),
            sectionHeader: NCADecryptor.sectionHeader(decryptedHeader: [UInt8](repeating: 0, count: 0xC00), index: 0),
            candidates: [NCADecryptor.KeyCandidate(label: "a key", key: key)],
            limit: 1 << 20,
            ncaBaseOffset: 0x200
        )) { error in
            guard case NCADecryptor.Error.unsupported = error else {
                return XCTFail("expected unsupported, got \(error)")
            }
        }
    }

    func testASectionWhosePositionOverflowsIsRefused() throws {
        let url = directory.appendingPathComponent("tiny2.bin")
        try Data([UInt8](repeating: 0, count: 0x400)).write(to: url)
        let reader = try FileRangeReader(url: url)
        defer { reader.close() }

        XCTAssertThrowsError(try SectionReader(
            reader: reader, sectionOffset: UInt64.max - 5, sectionLength: 0x100, key: key,
            ctrValue: 0, encryptionType: 3, ncaBaseOffset: 0
        )) { error in
            guard case SectionReader.Error.badGeometry = error else {
                return XCTFail("expected badGeometry, got \(error)")
            }
        }
    }

    func testAReadPastTheSectionIsRefused() throws {
        let c = Case(ncaBase: 0xB90, sectionInNCA: 0x4000, sectionIndex: 0)
        let (reader, section) = try makeReader(c, plain: plain, key: key)
        defer { reader.close() }
        XCTAssertThrowsError(try section.read(offset: 0x7F8, length: 0x10))
    }

    // MARK: - Choosing the key: hactool's one split

    private func header(
        rightsID: [UInt8], keyGenerationOld: UInt8 = 0x10, keyGeneration: UInt8 = 0
    ) -> NCAHeader {
        NCAHeader(
            magic: "NCA3", distributionType: 0, contentType: .program,
            keyGenerationOld: keyGenerationOld, keyAreaEncryptionKeyIndex: 0, contentSize: 0,
            programId: 0, contentIndex: 0, keyGeneration: keyGeneration, signatureKeyGeneration: 0,
            rightsId: rightsID, sectionStartOffsets: [], baseOffset: 0,
            raw: [UInt8](repeating: 0, count: 0xC00)
        )
    }

    private let rights = (0..<16).map { UInt8(0xC0 &+ $0) }
    private let titleKey = Array(0..<16).map { UInt8(0x70 &+ $0) }
    private let kek0f = Array(0..<16).map { UInt8(0x0F &+ $0 &* 3) }
    private let kek00 = Array(0..<16).map { UInt8(0x90 &+ $0) }

    private func hex(_ b: [UInt8]) -> String { b.map { String(format: "%02x", $0) }.joined() }

    private func sectionHeader() -> NCADecryptor.SectionHeader {
        NCADecryptor.sectionHeader(decryptedHeader: [UInt8](repeating: 0, count: 0xC00), index: 0)
    }

    private func ticket(encryptingWith kek: [UInt8], revision: Int) throws -> NCADecryptor.Ticket {
        NCADecryptor.Ticket(
            rightsID: hex(rights),
            encryptedTitleKey: try AESXTS.ECB.encryptBlock(titleKey, key: kek),
            masterKeyRevision: revision
        )
    }

    /// Revision 15 (0x0F), as in the device report, picks titlekek_0f, and the key it
    /// derives is AES-ECB of the ticket's block under that titlekek.
    func testARightsIDNCAUsesTheTitleKeyUnderTheNCAsRevision() throws {
        let keys = try KeySet.parse("titlekek_0f = \(hex(kek0f))\ntitlekek_00 = \(hex(kek00))")
        let h = header(rightsID: rights)   // generation 0x10 -> revision 0x0F
        XCTAssertEqual(h.masterKeyRevision, 0x0F)

        let candidates = NCADecryptor.sectionKeyCandidates(
            header: h, section: sectionHeader(), ticket: try ticket(encryptingWith: kek0f, revision: 0), keys: keys
        )
        XCTAssertEqual(candidates.first?.key, titleKey)
        XCTAssertTrue(candidates.first?.label.contains("titlekek_0f") == true)
        XCTAssertTrue(candidates.first?.label.contains("NCA's") == true)
        // The second candidate is the ticket's own revision, under a different kek, so
        // it derives a different (wrong) key; the master hash is what would reject it.
        XCTAssertEqual(candidates.count, 2)
        XCTAssertNotEqual(candidates[1].key, titleKey)
        for candidate in candidates { XCTAssertFalse(candidate.label.contains(hex(titleKey))) }
    }

    func testAMissingTitlekekYieldsNoCandidateRatherThanAGuess() throws {
        let keys = try KeySet.parse("titlekek_00 = \(hex(kek00))")
        let candidates = NCADecryptor.sectionKeyCandidates(
            header: header(rightsID: rights), section: sectionHeader(),
            ticket: try ticket(encryptingWith: kek0f, revision: 0x0F), keys: keys
        )
        // Only the ticket's revision (0x0F) differs from the NCA's... both are 0x0F
        // here, so the one titlekek it needs is absent and nothing is offered.
        XCTAssertTrue(candidates.isEmpty)
    }

    func testARightsIDNCAWithoutATicketHasNoCandidatesAndIgnoresTheKeyArea() throws {
        let keys = try KeySet.parse(
            "titlekek_0f = \(hex(kek0f))\nkey_area_key_application_0f = \(hex(kek00))"
        )
        XCTAssertTrue(NCADecryptor.sectionKeyCandidates(
            header: header(rightsID: rights), section: sectionHeader(), ticket: nil, keys: keys
        ).isEmpty)
    }

    func testAnNCAWithoutARightsIDUsesTheKeyAreaAndNeverTheTicket() throws {
        let keys = try KeySet.parse(
            "titlekek_0f = \(hex(kek0f))\nkey_area_key_application_0f = \(hex(kek00))"
        )
        let candidates = NCADecryptor.sectionKeyCandidates(
            header: header(rightsID: [UInt8](repeating: 0, count: 16)), section: sectionHeader(),
            ticket: try ticket(encryptingWith: kek0f, revision: 0x0F), keys: keys
        )
        XCTAssertEqual(candidates.count, 2)
        XCTAssertTrue(candidates.allSatisfy { $0.label.contains("key_area_key_application_0f") })
        XCTAssertFalse(candidates.contains { $0.label.contains("title key") })
    }

    // MARK: - The ticket

    private func ticketBytes(rights: [UInt8], keyType: UInt8, revision: UInt8, titleKeyBlock: [UInt8]) -> [UInt8] {
        var t = [UInt8](repeating: 0, count: 0x400)
        SyntheticPackage.put(&t, 0, SyntheticPackage.u32(0x010000))   // RSA-2048-PSS
        let data = 0x240
        SyntheticPackage.put(&t, data + 0x40, titleKeyBlock)
        t[data + 0x141] = keyType
        t[data + 0x145] = revision
        SyntheticPackage.put(&t, data + 0x160, rights)
        return t
    }

    func testTheTicketIsFoundByItsRightsIDAndItsFieldsAreRead() throws {
        let block = (0..<16).map { UInt8(0xE0 &+ $0) }
        let t = ticketBytes(rights: rights, keyType: 0, revision: 0x0F, titleKeyBlock: block)
        let parsed = try NCADecryptor.ticket(from: t, expectedRightsID: rights)
        XCTAssertEqual(parsed.encryptedTitleKey, block)
        XCTAssertEqual(parsed.masterKeyRevision, 0x0F)
        XCTAssertEqual(parsed.rightsID, hex(rights))
    }

    func testAWrongTicketIsRefused() {
        var other = rights
        other[0] ^= 0xFF
        let t = ticketBytes(rights: other, keyType: 0, revision: 0, titleKeyBlock: [UInt8](repeating: 1, count: 16))
        XCTAssertThrowsError(try NCADecryptor.ticket(from: t, expectedRightsID: rights)) { error in
            guard case NCADecryptor.Error.noTicket = error else {
                return XCTFail("expected noTicket, got \(error)")
            }
        }
    }

    func testAPersonalisedTicketIsRefusedByName() {
        let t = ticketBytes(rights: rights, keyType: 1, revision: 0, titleKeyBlock: [UInt8](repeating: 1, count: 16))
        XCTAssertThrowsError(try NCADecryptor.ticket(from: t, expectedRightsID: rights)) { error in
            guard case NCADecryptor.Error.unsupportedTitleKeyType(let type) = error else {
                return XCTFail("expected unsupportedTitleKeyType, got \(error)")
            }
            XCTAssertEqual(type, 1)
        }
    }
}
