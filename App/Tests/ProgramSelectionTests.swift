import XCTest

/// Tests for choosing which Program NCA a build may extract.
///
/// **What this is protecting against.** The extractor used to walk the game's folder in
/// file-name order and take the first container holding *any* Program NCA. A folder
/// holding a base game and its update has two, and an update's package sorts beside the
/// base game's — so the update could be chosen. An update's RomFS is a patch (BKTR)
/// section describing differences from the base game, not a filesystem, so reading it as
/// one fails its integrity check for a reason that has nothing to do with the key.
///
/// Nothing here touches a file or a game: a candidate is a container name and a title ID,
/// which is exactly what the decision is allowed to depend on. That is the point of the
/// split — the rule can be tested without a dump, a key or a package.
final class ProgramSelectionTests: XCTestCase {

    // MARK: - What a title ID says

    /// The three examples are upstream's: `dm/games/010015100B514000/README.md` gives
    /// Super Mario Bros. Wonder's base game and update, and add-on content is the base
    /// plus `0x1000`.
    func testAKnownTitleIDIsClassifiedByItsVariantBits() {
        XCTAssertEqual(ProgramTitle.kind(of: 0x0100_1510_0B51_4000), .base)
        XCTAssertEqual(ProgramTitle.kind(of: 0x0100_1510_0B51_4800), .update)
        XCTAssertEqual(ProgramTitle.kind(of: 0x0100_1510_0B51_5000), .addOnContent)
    }

    /// **This is the regression for a 12-bit mask.** `0x1000` is bit 12, so a mask of
    /// `0xFFF` cannot see it and every add-on content title reads exactly like its base
    /// game. A DLC package would then have been accepted as the game.
    func testAddOnContentIsNotMistakenForItsBaseGame() {
        let base: UInt64 = 0x0100_1510_0B51_4000
        let first = base + 0x1000
        let second = base + 0x1001

        XCTAssertEqual(ProgramTitle.variantMask, 0x1FFF)
        XCTAssertNotEqual(ProgramTitle.kind(of: first), .base)
        XCTAssertEqual(ProgramTitle.kind(of: first), .addOnContent)
        XCTAssertEqual(ProgramTitle.kind(of: second), .addOnContent)
        // The mask must also be wide enough to hold the add-on variant it compares to.
        XCTAssertGreaterThan(ProgramTitle.variantMask, ProgramTitle.addOnVariant)
    }

    func testAnUnrecognisedVariantIsUnknownRatherThanGuessed() {
        // 0x400 is neither the base, the update, nor add-on content.
        XCTAssertEqual(ProgramTitle.kind(of: 0x0100_1510_0B51_4400), .unknown)
        XCTAssertEqual(ProgramTitle.kind(of: 0x0100_1510_0B51_4C00), .unknown)
        // A system module's ID is not a base game either: `0100000000000001` has variant
        // 0x001, and treating an unrecognised variant as a base would let a container that
        // is not a game be extracted as one.
        XCTAssertEqual(ProgramTitle.kind(of: 0x0100_0000_0000_0001), .unknown)
    }

    /// An update and each add-on content title map back to the same base game, which is
    /// what makes "is this the base for that?" answerable at all.
    func testEveryVariantMapsBackToItsBaseGame() {
        let base: UInt64 = 0x0100_1510_0B51_4000
        XCTAssertEqual(ProgramTitle.base(of: base), base)
        XCTAssertEqual(ProgramTitle.base(of: base + 0x800), base)
        XCTAssertEqual(ProgramTitle.base(of: base + 0x1000), base)
        XCTAssertEqual(ProgramTitle.base(of: base + 0x1007), base)
    }

    func testATitleIDIsPrintedAsSixteenHexDigits() {
        XCTAssertEqual(ProgramTitle.text(0x0100_1510_0B51_4000), "010015100b514000")
        XCTAssertEqual(ProgramTitle.text(0x0100_1510_0B51_4000).count, 16)
    }

    // MARK: - Which container is used

    /// The reported failure: the update's package sorts first, so file-name order picks
    /// the update. The base game must still be the one chosen.
    func testTheBaseGameIsChosenEvenWhenTheUpdateSortsFirst() {
        let decision = ProgramSelector.decide([
            candidate("01-update.nsp", 0x0100_1510_0B51_4800),
            candidate("02-base.nsp", 0x0100_1510_0B51_4000)
        ])

        guard case .base(let chosen) = decision else {
            return XCTFail("expected the base game to be chosen, got \(decision)")
        }
        XCTAssertEqual(chosen.containerName, "02-base.nsp")
        XCTAssertEqual(chosen.programID, 0x0100_1510_0B51_4000)
        XCTAssertTrue(ProgramSelector.isBase(decision))
    }

    /// The same folder in any order decides the same way. A folder is listed in whatever
    /// order the filesystem gives, so a decision that depended on it would be a decision
    /// that changed between runs.
    func testTheDecisionDoesNotDependOnTheOrderTheCandidatesArriveIn() {
        let candidates = [
            candidate("b.nsp", 0x0100_1510_0B51_4000),
            candidate("a.nsp", 0x0100_1510_0B51_4800),
            candidate("c.nsp", 0x0100_1510_0B51_5000)
        ]

        let chosen = candidates.permutations().map { order -> String in
            guard case .base(let picked) = ProgramSelector.decide(order) else { return "no base" }
            return picked.containerName
        }
        XCTAssertEqual(Set(chosen), ["b.nsp"], "every ordering must pick the same container")
    }

    /// Two containers holding the *same* base game are the same game: either may be
    /// used, and the choice is still deterministic.
    func testTwoContainersWithTheSameBaseGameAreNotAmbiguous() {
        let decision = ProgramSelector.decide([
            candidate("z-copy.nsp", 0x0100_1510_0B51_4000),
            candidate("a-original.nsp", 0x0100_1510_0B51_4000)
        ])

        guard case .base(let chosen) = decision else {
            return XCTFail("one game in two containers is not ambiguous, got \(decision)")
        }
        XCTAssertEqual(chosen.containerName, "a-original.nsp")
    }

    func testABaseGameOnItsOwnIsChosen() {
        guard case .base(let chosen) = ProgramSelector.decide([candidate("game.nsp", 0x0100_1510_0B51_4000)])
        else { return XCTFail("a lone base game must be chosen") }
        XCTAssertEqual(chosen.kind, .base)
    }

    /// Two *different* games is a question only the user can answer, so it is refused
    /// rather than guessed between.
    ///
    /// Both IDs are real base games — `010015100B514000` is Super Mario Bros. Wonder and
    /// `0100A6301214E000` is Fire Emblem Engage, from upstream's game notes. The second has
    /// to be a genuine base: `0100000000000001` is a system module with variant `0x001`,
    /// which `ProgramTitle` reports as unknown, and two bases would then not be present.
    func testTwoDifferentBaseGamesAreRefusedRatherThanPickedBetween() {
        let decision = ProgramSelector.decide([
            candidate("one.nsp", 0x0100_1510_0B51_4000),
            candidate("two.nsp", 0x0100_A630_1214_E000)
        ])

        guard case .ambiguous(let bases) = decision else {
            return XCTFail("two different base games must be ambiguous, got \(decision)")
        }
        XCTAssertEqual(bases.count, 2)
        XCTAssertEqual(Set(bases.map { $0.programID }),
                       [0x0100_1510_0B51_4000, 0x0100_A630_1214_E000])
    }

    /// The Core Keeper shape: update packages and nothing else. It must be reported as
    /// update-only — not as "no Program NCA", and never silently extracted.
    func testAFolderHoldingOnlyAnUpdateIsReportedAsUpdateOnly() {
        let decision = ProgramSelector.decide([
            candidate("game [v65536].nsp", 0x0100_1510_0B51_4800)
        ])

        guard case .updateOnly(let updates) = decision else {
            return XCTFail("expected updateOnly, got \(decision)")
        }
        XCTAssertEqual(updates.count, 1)
        XCTAssertEqual(updates[0].kind, .update)
        XCTAssertFalse(ProgramSelector.isBase(decision))
    }

    func testAFolderHoldingOnlyAddOnContentHasNoBaseGame() {
        let decision = ProgramSelector.decide([candidate("dlc.nsp", 0x0100_1510_0B51_5000)])
        guard case .noBase(let others) = decision else {
            return XCTFail("expected noBase, got \(decision)")
        }
        XCTAssertEqual(others.count, 1)
        XCTAssertEqual(others[0].kind, .addOnContent)
    }

    func testAFolderHoldingOnlyAnUnrecognisedProgramIDHasNoBaseGame() {
        guard case .noBase = ProgramSelector.decide([candidate("odd.nsp", 0x0100_1510_0B51_4400)]) else {
            return XCTFail("an unknown variant is not a base game")
        }
    }

    func testAnEmptyFolderHasNoBaseGame() {
        guard case .noBase(let others) = ProgramSelector.decide([]) else {
            return XCTFail("an empty candidate set must be noBase")
        }
        XCTAssertTrue(others.isEmpty)
    }

    // MARK: - What the user is told

    /// Each blocked case has to say something different, because each needs a different
    /// action. These assert the message names the actual problem rather than one generic
    /// refusal for all of them.
    func testEveryBlockedReasonNamesItsOwnProblem() {
        let updateOnly = ProgramSelector.blockedReason(
            for: .updateOnly([candidate("u.nsp", 0x0100_1510_0B51_4800)])
        )
        XCTAssertTrue(updateOnly.contains("010015100b514800"), updateOnly)
        XCTAssertTrue(updateOnly.lowercased().contains("base game"), updateOnly)

        let ambiguous = ProgramSelector.blockedReason(for: .ambiguous([
            candidate("one.nsp", 0x0100_1510_0B51_4000),
            candidate("two.nsp", 0x0100_A630_1214_E000)
        ]))
        XCTAssertTrue(ambiguous.contains("one.nsp"), ambiguous)
        XCTAssertTrue(ambiguous.contains("two.nsp"), ambiguous)

        let empty = ProgramSelector.blockedReason(for: .noBase([]))
        XCTAssertTrue(empty.contains("No package"), empty)

        // The four reasons are four different sentences, not one reused four times.
        let reasons = [
            updateOnly,
            ambiguous,
            empty,
            ProgramSelector.blockedReason(for: .noBase([candidate("d.nsp", 0x0100_1510_0B51_5000)]))
        ]
        XCTAssertEqual(Set(reasons).count, reasons.count)
    }

    /// A container that could not be read at all is named, because "the base game is
    /// missing" and "a file could not be opened" need different fixes.
    func testAnUnreadableContainerIsNamedInTheReason() {
        let reason = ProgramSelector.blockedReason(
            for: .noBase([]),
            unreadable: ["broken.nsp"]
        )
        XCTAssertTrue(reason.contains("broken.nsp"), reason)
    }

    // MARK: - Helpers

    /// A candidate as the pipeline builds one: a container name, a title ID, and nothing
    /// else the decision is allowed to look at.
    private func candidate(_ container: String, _ programID: UInt64) -> ProgramSelector.Candidate {
        let member = PackageScan.Member(
            name: "program.nca",
            size: 0x1000,
            absoluteOffset: 0x1000,
            boundsProblem: nil,
            header: nil,
            headerError: nil,
            attempted: true
        )
        let scan = PackageScan(
            path: container,
            container: "PFS0",
            members: [member],
            ticketFiles: []
        )
        return ProgramSelector.Candidate(
            containerName: container,
            programID: programID,
            kind: ProgramTitle.kind(of: programID),
            container: URL(fileURLWithPath: "/synthetic/\(container)"),
            scan: scan,
            member: member
        )
    }
}

private extension Array {
    /// Every ordering of a short array, for the determinism test.
    func permutations() -> [[Element]] {
        guard count > 1 else { return [self] }
        var out: [[Element]] = []
        for (index, element) in enumerated() {
            var rest = self
            rest.remove(at: index)
            for tail in rest.permutations() { out.append([element] + tail) }
        }
        return out
    }
}
