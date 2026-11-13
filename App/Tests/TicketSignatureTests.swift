import XCTest

/// Tests for where a ticket's data begins, given its signature type.
///
/// **What was wrong.** The table that decided this was wrong for five of the seven
/// signature types: it treated `0x010001` and `0x010004` as `0x200` when they are `0x100`,
/// `0x010002` and `0x010005` as `0x100` when they are `0x3C`, `0x010003` as `0x100` when it
/// is `0x200`, and `0x010006` as `0x3C` when it is `0x14`. It went unnoticed because the
/// ticket lookup does not trust the table: it tries several offsets and lets a 128-bit
/// rights-ID match decide. A wrong table therefore cost a wasted read per wrong offset and
/// would have failed outright if the fallback list ever lost the right value.
///
/// The values below are switchbrew's (Ticket § Signature data): the signature starts at
/// `0x4`, the data follows it aligned to `0x40`, and the two ECDSA types carry a further
/// `0x40` of padding of their own.
final class TicketSignatureTests: XCTestCase {

    /// Every type, with the length switchbrew gives and the offset that follows from it.
    private let table: [(type: UInt32, length: Int, offset: Int)] = [
        (0x010000, 0x200, 0x240),   // RSA-4096 PKCS#1 v1.5, SHA-1
        (0x010001, 0x100, 0x140),   // RSA-2048 PKCS#1 v1.5, SHA-1
        (0x010002, 0x3C, 0x80),     // ECDSA, SHA-1
        (0x010003, 0x200, 0x240),   // RSA-4096 PKCS#1 v1.5, SHA-256
        (0x010004, 0x100, 0x140),   // RSA-2048 PKCS#1 v1.5, SHA-256
        (0x010005, 0x3C, 0x80),     // ECDSA, SHA-256
        (0x010006, 0x14, 0x40)      // HMAC-SHA1-160
    ]

    func testEverySignatureTypeHasSwitchbrewsLength() {
        for entry in table {
            XCTAssertEqual(
                NCADecryptor.ticketSignatureLength(entry.type),
                entry.length,
                "signature type \(String(format: "0x%06x", entry.type)) has the wrong length"
            )
        }
    }

    func testEverySignatureTypePutsItsDataAtTheAlignedOffset() {
        for entry in table {
            XCTAssertEqual(
                NCADecryptor.ticketDataOffset(signatureType: entry.type),
                entry.offset,
                "signature type \(String(format: "0x%06x", entry.type)) puts its data in the wrong place"
            )
        }
    }

    /// The two ECDSA types are the ones an "align only" rule gets wrong: `0x4 + 0x3C` is
    /// already `0x40`, so aligning alone would put the data at `0x40` — on the issuer —
    /// and the rights ID would never be found there.
    func testTheECDSATypesPadAFurtherBlock() {
        for type: UInt32 in [0x010002, 0x010005] {
            let alignedOnly = (0x4 + 0x3C + 0x3F) & ~0x3F
            XCTAssertEqual(alignedOnly, 0x40)
            XCTAssertEqual(NCADecryptor.ticketDataOffset(signatureType: type), 0x80)
        }
    }

    /// An offset this project does not know is refused rather than guessed at, so the
    /// caller falls back instead of trusting an invented length.
    func testAnUnknownSignatureTypeHasNoOffset() {
        XCTAssertNil(NCADecryptor.ticketSignatureLength(0x010007))
        XCTAssertNil(NCADecryptor.ticketDataOffset(signatureType: 0x010007))
        XCTAssertNil(NCADecryptor.ticketDataOffset(signatureType: 0))
        XCTAssertNil(NCADecryptor.ticketDataOffset(signatureType: 0xFFFF_FFFF))
    }

    /// The alignment rule itself, stated once: the data starts at the first `0x40`-byte
    /// boundary at or after the signature's end.
    func testTheDataIsAlignedToSixtyFourBytes() {
        for entry in table where entry.length != 0x3C {
            XCTAssertEqual(entry.offset % 0x40, 0, "offset \(entry.offset) is not aligned")
            XCTAssertGreaterThanOrEqual(entry.offset, 0x4 + entry.length)
            XCTAssertLessThan(entry.offset, 0x4 + entry.length + 0x40)
        }
    }

    // MARK: - Parsing a ticket, per signature type

    /// The point of the table: a real ticket of each type must be found at the offset the
    /// table gives. Each ticket here is built at the exact offset, so a table that moved
    /// would put the lookup on the wrong bytes — the fallback would still rescue it, which
    /// is why the offsets above are asserted directly as well.
    func testATicketOfEachSignatureTypeIsParsed() throws {
        let rightsID = (0..<16).map { UInt8(0xA0 &+ $0) }
        let titleKey = (0..<16).map { UInt8(0x10 &+ $0) }

        for entry in table {
            let ticket = makeTicket(
                signatureType: entry.type,
                dataOffset: entry.offset,
                rightsID: rightsID,
                titleKey: titleKey
            )

            let parsed = try NCADecryptor.ticket(from: ticket, expectedRightsID: rightsID)
            XCTAssertEqual(
                parsed.encryptedTitleKey, titleKey,
                "signature type \(String(format: "0x%06x", entry.type)) read the wrong title key block"
            )
            XCTAssertEqual(parsed.rightsID, rightsID.map { String(format: "%02x", $0) }.joined())
        }
    }

    /// A ticket whose type this project has never seen is still found, because the
    /// rights-ID match decides rather than the table. That is the property the fallbacks
    /// exist for, and it must not be lost by fixing the table.
    func testATicketWithAnUnknownSignatureTypeIsStillFoundByItsRightsID() throws {
        let rightsID = (0..<16).map { UInt8(0x40 &+ $0) }
        let titleKey = (0..<16).map { UInt8(0x70 &+ $0) }
        // 0x010007 is not in switchbrew's table. 0x240 is where a 0x200-byte signature
        // would put the data, which is in the fallback list.
        let ticket = makeTicket(
            signatureType: 0x010007,
            dataOffset: 0x240,
            rightsID: rightsID,
            titleKey: titleKey
        )

        let parsed = try NCADecryptor.ticket(from: ticket, expectedRightsID: rightsID)
        XCTAssertEqual(parsed.encryptedTitleKey, titleKey)
    }

    /// A ticket that does not carry the NCA's rights ID must not be accepted, whatever its
    /// signature type says: the 128-bit match is the only thing that decides.
    func testATicketWithTheWrongRightsIDIsRefused() {
        let rightsID = (0..<16).map { UInt8(0xA0 &+ $0) }
        let otherID = (0..<16).map { UInt8(0xB0 &+ $0) }
        let ticket = makeTicket(
            signatureType: 0x010000,
            dataOffset: 0x240,
            rightsID: otherID,
            titleKey: [UInt8](repeating: 0x11, count: 16)
        )

        XCTAssertThrowsError(try NCADecryptor.ticket(from: ticket, expectedRightsID: rightsID))
    }

    /// A "personalised" ticket (title key type 1) is refused by name rather than read as if
    /// it were common, because its key block is an RSA message, not an AES key.
    func testAPersonalisedTicketIsRefusedByName() {
        let rightsID = (0..<16).map { UInt8(0xA0 &+ $0) }
        var ticket = makeTicket(
            signatureType: 0x010000,
            dataOffset: 0x240,
            rightsID: rightsID,
            titleKey: [UInt8](repeating: 0x11, count: 16)
        )
        ticket[0x240 + 0x141] = 1

        XCTAssertThrowsError(try NCADecryptor.ticket(from: ticket, expectedRightsID: rightsID)) { error in
            guard case NCADecryptor.Error.unsupportedTitleKeyType(let type) = error else {
                return XCTFail("expected unsupportedTitleKeyType, got \(error)")
            }
            XCTAssertEqual(type, 1)
        }
    }

    /// An NCA with no rights ID has nothing to look a ticket up by, and says so instead of
    /// searching for an all-zero ID.
    func testAnAllZeroRightsIDIsRefused() {
        let ticket = makeTicket(
            signatureType: 0x010000,
            dataOffset: 0x240,
            rightsID: [UInt8](repeating: 0, count: 16),
            titleKey: [UInt8](repeating: 0x11, count: 16)
        )
        XCTAssertThrowsError(try NCADecryptor.ticket(
            from: ticket, expectedRightsID: [UInt8](repeating: 0, count: 16)
        ))
    }

    // MARK: - Helpers

    /// A ticket laid out as switchbrew describes it: the type at `0`, the signature data
    /// padded to `dataOffset`, then the ticket data with its title key block at `+0x40`
    /// and its rights ID at `+0x160`.
    ///
    /// The bytes are zeros apart from the fields the reader looks at: nothing here is a
    /// real ticket, a real key, or game content.
    private func makeTicket(
        signatureType: UInt32,
        dataOffset: Int,
        rightsID: [UInt8],
        titleKey: [UInt8]
    ) -> [UInt8] {
        var ticket = [UInt8](repeating: 0, count: dataOffset + 0x2C0)

        // Signature type, little-endian at 0.
        for i in 0..<4 {
            ticket[i] = UInt8(truncatingIfNeeded: signatureType >> (8 * UInt32(i)))
        }
        // Title key block at data + 0x40.
        ticket.replaceSubrange((dataOffset + 0x40)..<(dataOffset + 0x50), with: titleKey)
        // Title key type 0 (common) at data + 0x141, master key revision at +0x145.
        ticket[dataOffset + 0x141] = 0
        ticket[dataOffset + 0x145] = 0
        // Rights ID at data + 0x160.
        ticket.replaceSubrange((dataOffset + 0x160)..<(dataOffset + 0x170), with: rightsID)

        return ticket
    }
}
