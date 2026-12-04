import XCTest

final class GameFactsTests: XCTestCase {
    func testVerifiedFactsFlowIntoPackagedGameIdentity() {
        let original = GameRecord(
            titleID: "",
            name: "The King is Watching",
            version: "",
            buildID: "",
            files: [],
            notes: []
        )
        let facts = GameFactsState()
        facts.merge(GameFacts(titleID: "0100f2b023a26000"))
        facts.merge(GameFacts(moduleBuildID: "ee65f65be0d5598bbaaf526bb3b73d37"))
        let resolved = facts.applying(to: original)
        XCTAssertEqual(resolved.titleID, "0100f2b023a26000")
        XCTAssertEqual(resolved.buildID, "ee65f65be0d5598bbaaf526bb3b73d37")
        XCTAssertEqual(resolved.name, original.name)
        XCTAssertEqual(resolved.version, original.version)
        XCTAssertEqual(resolved.files, original.files)
    }

    func testAbsentOrEmptyFactsDoNotEraseExistingIdentity() {
        let original = GameRecord(
            titleID: "0100f2b023a26000",
            name: "The King is Watching",
            version: "1.0",
            buildID: "ee65f65be0d5598bbaaf526bb3b73d37",
            files: [],
            notes: []
        )
        let facts = GameFactsState()
        facts.merge(GameFacts(titleID: "", moduleBuildID: nil))
        XCTAssertEqual(facts.applying(to: original), original)
    }
}
