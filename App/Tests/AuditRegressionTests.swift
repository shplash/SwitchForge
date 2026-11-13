import XCTest
import Foundation

/// Regressions for three defects an independent audit found, each of which made the app
/// report something that was not true.
///
/// Nothing here needs a game, a key file from a real console or a device. The key values
/// below are made up: what is being tested is which *names* the scanner demands, never a
/// value, and no test ever prints one.
final class AuditRegressionTests: XCTestCase {

    // MARK: - M2: an unknown content type is not a Program NCA

    /// The byte at 0x205 has six values this project knows. Everything else used to be
    /// promoted to `.program` by `?? .program`, which is the one kind of NCA the
    /// extractors act on: a content type added in a later system version, or a damaged
    /// byte, silently became the game's code.
    func testAKnownContentTypeKeepsItsValue() {
        let known: [(UInt8, NCAHeader.ContentType, String)] = [
            (0, .program, "Program"),
            (1, .meta, "Meta"),
            (2, .control, "Control"),
            (3, .manual, "Manual"),
            (4, .data, "Data"),
            (5, .publicData, "PublicData")
        ]
        for (raw, expected, label) in known {
            let type = NCAHeader.ContentType(raw: raw)
            XCTAssertEqual(type, expected, "0x\(String(format: "%02x", raw)) should be \(expected)")
            XCTAssertEqual(type.raw, raw, "a known type must keep the byte it came from")
            XCTAssertEqual(type.label, label)
        }
    }

    /// **The regression.** An unrecognised byte is its own case, and it keeps the byte
    /// so the log can say what was actually there.
    func testAnUnknownContentTypeIsNotProgram() {
        for raw: UInt8 in [6, 7, 0x10, 0x7F, 0xFF] {
            let type = NCAHeader.ContentType(raw: raw)
            XCTAssertNotEqual(type, .program, "0x\(String(format: "%02x", raw)) must not be Program")
            XCTAssertEqual(type, .unknown(raw))
            XCTAssertEqual(type.raw, raw)
            XCTAssertTrue(
                type.label.contains(String(format: "0x%02x", raw)),
                "the label must name the byte: \(type.label)"
            )
        }
    }

    /// The consequence that matters: a container whose only NCA is an unknown type has
    /// no Program NCA, so nothing can be extracted from it as game code.
    func testAContainerOfUnknownContentTypesHasNoProgramNCA() {
        let scan = scan(header: header(contentType: .unknown(6)))
        XCTAssertNil(scan.programNCA, "an unknown content type must never be chosen as the game")
        XCTAssertNil(scan.titleID)
        XCTAssertEqual(scan.ncas.count, 1, "the header still parsed; it is its type that is unknown")
    }

    func testAContainerWithAProgramNCAStillFindsIt() {
        let scan = scan(header: header(contentType: .program))
        XCTAssertEqual(scan.programNCA?.name, "program.nca")
    }

    // MARK: - H3: a rights-ID NCA needs a titlekek, not a key area key

    /// **The regression.** A retail NCA carries a rights ID, and its section key is the
    /// ticket's title key — decrypted with `titlekek_<rev>`. The key area is not read for
    /// it at all. Checking only `key_area_key_*` reported a healthy key file while the
    /// title key could not be derived, and the build then failed later for a reason that
    /// looked like a bad dump.
    func testARightsIDNCANeedsATitlekekEvenWhenTheKeyAreaKeyIsPresent() throws {
        // The key area key the old check demanded, present and correct-looking.
        let keys = try KeySet.parse("""
        header_key = \(String(repeating: "ab", count: 32))
        key_area_key_application_0f = \(String(repeating: "cd", count: 16))
        """)

        let missing = scan(header: header(rightsID: rights, keyGenerationOld: 0x10)).missingKeys(in: keys)
        XCTAssertTrue(
            missing.contains("titlekek_0f"),
            "a rights-ID NCA at revision 15 needs titlekek_0f; the report said \(missing)"
        )
    }

    /// The same NCA with the titlekek present and a ticket in the container needs
    /// nothing, so the report is not permanently complaining.
    func testARightsIDNCAWithItsTitlekekAndTicketNeedsNothing() throws {
        let keys = try KeySet.parse("""
        header_key = \(String(repeating: "ab", count: 32))
        titlekek_0f = \(String(repeating: "ef", count: 16))
        """)

        let missing = scan(
            header: header(rightsID: rights, keyGenerationOld: 0x10),
            ticketFiles: [PackageScan.TicketFile(name: "game.tik", absoluteOffset: 0x100, size: 0x2C0)]
        ).missingKeys(in: keys)
        XCTAssertEqual(missing, [], "nothing should be reported missing, got \(missing)")
    }

    /// **The revision matters.** A titlekek for the wrong revision does not decrypt this
    /// NCA's title key, so it must not satisfy the check.
    func testATitlekekForAnotherRevisionDoesNotSatisfyIt() throws {
        let keys = try KeySet.parse("""
        header_key = \(String(repeating: "ab", count: 32))
        titlekek_0e = \(String(repeating: "ef", count: 16))
        """)

        let missing = scan(header: header(rightsID: rights, keyGenerationOld: 0x10)).missingKeys(in: keys)
        XCTAssertTrue(missing.contains("titlekek_0f"), "revision 14 is not revision 15; got \(missing)")
    }

    /// Without a ticket nothing can turn the titlekek into this title's key, and that is
    /// a missing input rather than a key name, so it is reported as one.
    func testARightsIDNCAWithNoTicketSaysSo() throws {
        let keys = try KeySet.parse("""
        header_key = \(String(repeating: "ab", count: 32))
        titlekek_0f = \(String(repeating: "ef", count: 16))
        """)

        let missing = scan(header: header(rightsID: rights, keyGenerationOld: 0x10)).missingKeys(in: keys)
        XCTAssertEqual(missing.count, 1, "got \(missing)")
        XCTAssertTrue(missing[0].contains("ticket"), "the report must ask for the ticket: \(missing)")
        XCTAssertTrue(missing[0].contains("c0c1c2c3"), "it must name the rights ID: \(missing)")
    }

    /// An NCA without a rights ID is unchanged: it is decrypted with a key area key, and
    /// no titlekek is involved.
    func testAnNCAWithoutARightsIDStillNeedsItsKeyAreaKey() throws {
        let keys = try KeySet.parse("""
        header_key = \(String(repeating: "ab", count: 32))
        titlekek_0f = \(String(repeating: "ef", count: 16))
        """)

        let missing = scan(header: header(rightsID: [UInt8](repeating: 0, count: 16), keyGenerationOld: 0x10))
            .missingKeys(in: keys)
        XCTAssertEqual(missing, ["key_area_key_application_0f"], "got \(missing)")
    }

    // MARK: - M8: a stop reaches the IVFC walk, not only the file boundary

    /// **The regression.** The full IVFC walk hashes the whole section a block at a time,
    /// which on a real game runs for minutes. It had no cancellation check at all, so a
    /// stop only landed once the walk had finished and the first file was reached.
    func testTheIVFCWalkStopsWhenItIsAskedTo() throws {
        let built = SyntheticRomFS.build()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ivfc-cancel-\(UUID().uuidString).bin")
        try Data(built.section).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let reader = try FileRangeReader(url: url)
        defer { reader.close() }
        let section = try SectionReader(
            reader: reader,
            sectionOffset: 0,
            sectionLength: UInt64(built.section.count),
            key: [],
            ctrValue: 0,
            encryptionType: 1,          // the fixture's section is stored in the clear
            ncaBaseOffset: 0
        )
        let ivfc = try IVFC.parse(built.ivfcHeader)

        // The same section verifies when nothing is stopping it, so the refusal below is
        // the cancellation and not a broken fixture.
        XCTAssertNoThrow(try IVFC.verify(section: section, header: ivfc))

        XCTAssertThrowsError(try IVFC.verify(section: section, header: ivfc, isCancelled: { true })) { error in
            guard case IVFC.Error.cancelled = error else {
                return XCTFail("expected IVFC.Error.cancelled, got \(error)")
            }
        }
    }

    /// A stop is asked for at every block, so one that arrives part way through the walk
    /// is seen then rather than at the end.
    func testTheIVFCWalkAsksAtEveryBlock() throws {
        let built = SyntheticRomFS.build()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ivfc-ask-\(UUID().uuidString).bin")
        try Data(built.section).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let reader = try FileRangeReader(url: url)
        defer { reader.close() }
        let section = try SectionReader(
            reader: reader, sectionOffset: 0, sectionLength: UInt64(built.section.count),
            key: [], ctrValue: 0, encryptionType: 1, ncaBaseOffset: 0
        )
        let ivfc = try IVFC.parse(built.ivfcHeader)

        var asked = 0
        _ = try IVFC.verify(section: section, header: ivfc, isCancelled: { asked += 1; return false })

        let blocks = Int((built.imageLength + (UInt64(1) << UInt64(built.blockSizeLog2)) - 1)
            >> UInt64(built.blockSizeLog2))
        XCTAssertGreaterThanOrEqual(
            asked, blocks,
            "the walk must ask once per data block: asked \(asked) for \(blocks) block(s)"
        )
    }

    // MARK: - M1: a pruned record takes its folder with it, and never the active one

    /// An ordinary run touches nothing: below the limit there is no excess to drop, so
    /// no folder is removed.
    func testNothingIsDroppedBelowTheLimit() {
        let ids = (0..<5).map { _ in UUID() }
        XCTAssertEqual(BuildPruner.dropped(fromNewestFirst: ids, active: nil), [])
        XCTAssertEqual(BuildPruner.dropped(fromNewestFirst: ids, active: nil, keep: 5), [])
    }

    /// Past the limit, exactly the oldest ones go — the tail of a newest-first list.
    func testTheOldestRecordsPastTheLimitAreDropped() {
        let ids = (0..<23).map { _ in UUID() }
        let dropped = BuildPruner.dropped(fromNewestFirst: ids, active: nil)
        XCTAssertEqual(dropped, Array(ids.suffix(3)))
        XCTAssertEqual(ids.count - dropped.count, 20)
    }

    /// **The protection that matters.** The running build is never dropped even when it
    /// is older than the cut, because its folder holds the output being written.
    func testTheActiveBuildIsNeverDropped() {
        let ids = (0..<25).map { _ in UUID() }
        let active = ids[24]                      // the oldest, and past the cut
        let dropped = BuildPruner.dropped(fromNewestFirst: ids, active: active)
        XCTAssertFalse(dropped.contains(active), "the running build's folder must survive")
        XCTAssertEqual(dropped.count, 4, "only the four other excess records go")
        XCTAssertEqual(Set(dropped), Set(ids.suffix(5)).subtracting([active]))
    }

    /// An active build inside the kept window changes nothing.
    func testAnActiveBuildInsideTheWindowDoesNotChangeTheDrop() {
        let ids = (0..<22).map { _ in UUID() }
        let dropped = BuildPruner.dropped(fromNewestFirst: ids, active: ids[0])
        XCTAssertEqual(dropped, Array(ids.suffix(2)))
    }

    /// A nonsensical limit is refused rather than deleting everything.
    func testANegativeLimitDropsNothing() {
        let ids = (0..<5).map { _ in UUID() }
        XCTAssertEqual(BuildPruner.dropped(fromNewestFirst: ids, active: nil, keep: -1), [])
    }

    // MARK: - Helpers

    private let rights = (0..<16).map { UInt8(0xC0 &+ $0) }
    /// A header whose master key revision is 15 when `keyGenerationOld` is 0x10, which is
    /// what `NCAHeader.masterKeyRevision` computes from switchbrew's rule.
    private func header(
        contentType: NCAHeader.ContentType = .program,
        rightsID: [UInt8] = [UInt8](repeating: 0, count: 16),
        keyGenerationOld: UInt8 = 0x10
    ) -> NCAHeader {
        NCAHeader(
            magic: "NCA3", distributionType: 0, contentType: contentType,
            keyGenerationOld: keyGenerationOld, keyAreaEncryptionKeyIndex: 0, contentSize: 0,
            programId: 0x0100_1510_0B51_4000, contentIndex: 0, keyGeneration: 0,
            signatureKeyGeneration: 0,
            rightsId: rightsID, sectionStartOffsets: [], baseOffset: 0,
            raw: [UInt8](repeating: 0, count: 0xC00)
        )
    }

    private func scan(
        header: NCAHeader,
        ticketFiles: [PackageScan.TicketFile] = []
    ) -> PackageScan {
        let member = PackageScan.Member(
            name: "program.nca",
            size: 0x1000,
            absoluteOffset: 0x1000,
            boundsProblem: nil,
            header: header,
            headerError: nil,
            attempted: true
        )
        return PackageScan(
            path: "game.nsp",
            container: "PFS0",
            members: [member],
            ticketFiles: ticketFiles
        )
    }
}
