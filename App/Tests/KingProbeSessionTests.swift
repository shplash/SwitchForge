import Foundation
import XCTest

final class KingProbeSessionTests: XCTestCase {
    private enum Failure: Error { case refused }

    private final class Fixture {
        var events: [String] = []
        var failure: String?
        var probePasses = true

        func step(_ name: String) throws {
            events.append(name)
            if failure == name { throw Failure.refused }
        }

        func session() -> KingProbeSession {
            KingProbeSession(operations: .init(
                block: { self.events.append("block") },
                prepare: { try self.step("prepare") },
                stageA: { try self.step("stageA") },
                execute: { try self.step("execute"); return self.probePasses },
                stageB: { try self.step("stageB") },
                validateGame: { try self.step("validateGame") },
                launchGame: { self.events.append("launchGame") }
            ))
        }
    }

    func testBeginStopsAfterDurableStageA() {
        let fixture = Fixture()
        let session = fixture.session()
        XCTAssertTrue(session.begin())
        XCTAssertEqual(session.phase, .ready)
        XCTAssertEqual(fixture.events, ["block", "prepare", "stageA"])
        XCTAssertFalse(session.continueGame())
        XCTAssertEqual(fixture.events, ["block", "prepare", "stageA"])
    }

    func testSetupFailureNeverExecutesOrUnblocks() {
        let fixture = Fixture()
        fixture.failure = "prepare"
        let session = fixture.session()
        XCTAssertFalse(session.begin())
        XCTAssertFalse(session.continueProbe())
        XCTAssertFalse(session.continueGame())
        XCTAssertEqual(session.phase, .failed)
        XCTAssertEqual(fixture.events, ["block", "prepare"])
    }

    func testStageAFailureNeverCallsGuestFunction() {
        let fixture = Fixture()
        fixture.failure = "stageA"
        let session = fixture.session()
        XCTAssertFalse(session.begin())
        XCTAssertFalse(session.continueProbe())
        XCTAssertFalse(session.continueGame())
        XCTAssertEqual(fixture.events, ["block", "prepare", "stageA"])
    }

    func testExplicitContinueCallsOnlyProbeAndPersistsStageB() {
        let fixture = Fixture()
        let session = fixture.session()
        XCTAssertTrue(session.begin())
        XCTAssertTrue(session.continueProbe())
        XCTAssertEqual(session.phase, .passed)
        XCTAssertEqual(fixture.events, ["block", "prepare", "stageA", "execute", "stageB"])
        XCTAssertFalse(session.continueProbe())
        XCTAssertFalse(session.begin())
    }

    func testExecutionTimeStageAFailureCannotWriteStageBOrLaunch() {
        let fixture = Fixture()
        let session = fixture.session()
        XCTAssertTrue(session.begin())
        fixture.failure = "execute"
        XCTAssertFalse(session.continueProbe())
        XCTAssertEqual(session.phase, .failed)
        XCTAssertFalse(session.continueGame())
        XCTAssertEqual(fixture.events, ["block", "prepare", "stageA", "execute"])
    }

    func testStageBFailureCannotLaunchGame() {
        let fixture = Fixture()
        fixture.failure = "stageB"
        let session = fixture.session()
        XCTAssertTrue(session.begin())
        XCTAssertFalse(session.continueProbe())
        XCTAssertFalse(session.continueGame())
        XCTAssertEqual(session.phase, .failed)
        XCTAssertFalse(fixture.events.contains("launchGame"))
    }

    func testFailedProbeCannotLaunchGame() {
        let fixture = Fixture()
        fixture.probePasses = false
        let session = fixture.session()
        XCTAssertTrue(session.begin())
        XCTAssertFalse(session.continueProbe())
        XCTAssertFalse(session.continueGame())
        XCTAssertEqual(session.phase, .failed)
        XCTAssertEqual(fixture.events.last, "stageB")
    }

    func testGameContinuationRequiresFullValidation() {
        let fixture = Fixture()
        let session = fixture.session()
        XCTAssertTrue(session.begin())
        XCTAssertTrue(session.continueProbe())
        fixture.failure = "validateGame"
        XCTAssertFalse(session.continueGame())
        XCTAssertEqual(session.phase, .passed)
        XCTAssertFalse(fixture.events.contains("launchGame"))
        fixture.failure = nil
        XCTAssertTrue(session.continueGame())
        XCTAssertEqual(session.phase, .continued)
        XCTAssertEqual(Array(fixture.events.suffix(2)), ["validateGame", "launchGame"])
        XCTAssertFalse(session.continueGame())
    }

    func testTwoRunsEachRequireTheirOwnContinue() {
        let fixture = Fixture()
        let first = fixture.session()
        XCTAssertTrue(first.begin())
        XCTAssertTrue(first.continueProbe())
        let second = fixture.session()
        XCTAssertTrue(second.begin())
        XCTAssertEqual(second.phase, .ready)
        XCTAssertEqual(fixture.events.filter { $0 == "execute" }.count, 1)
        XCTAssertTrue(second.continueProbe())
        XCTAssertEqual(fixture.events.filter { $0 == "execute" }.count, 2)
        XCTAssertFalse(fixture.events.contains("launchGame"))
    }

    func testNoContinueIsAcceptedBeforeBegin() {
        let fixture = Fixture()
        let session = fixture.session()
        XCTAssertFalse(session.continueProbe())
        XCTAssertFalse(session.continueGame())
        XCTAssertTrue(fixture.events.isEmpty)
    }
}
