import Foundation
import XCTest

final class KingProbeRuntimeStateTests: XCTestCase {
    private final class LockedCount {
        private let lock = NSLock()
        private var count = 0
        func increment() {
            lock.lock()
            count += 1
            lock.unlock()
        }
        var value: Int {
            lock.lock()
            defer { lock.unlock() }
            return count
        }
    }

    func testNormalPreparationExcludesProbeAdmission() {
        let state = KingProbeRuntimeState()
        XCTAssertEqual(state.admitNormal(), .admitted)
        XCTAssertFalse(state.beginProbe(id: UUID()))
        XCTAssertEqual(state.admitNormal(), .denied)
        state.finishNormal(success: false, message: "refused")
        XCTAssertFalse(state.snapshot.busy)
        XCTAssertTrue(state.beginProbe(id: UUID()))
    }

    func testProbeFailureKeepsNormalStartupBlocked() {
        let state = KingProbeRuntimeState()
        let id = UUID()
        XCTAssertTrue(state.beginProbe(id: id))
        XCTAssertEqual(state.admitNormal(), .denied)
        state.finishProbe(id: id, phase: .failed, message: "refused")
        XCTAssertFalse(state.snapshot.busy)
        XCTAssertEqual(state.admitNormal(), .denied)
        XCTAssertTrue(state.beginProbe(id: UUID()))
    }

    func testNormalSuccessCannotStartProbe() {
        let state = KingProbeRuntimeState()
        XCTAssertEqual(state.admitNormal(), .admitted)
        state.finishNormal(success: true, message: nil)
        XCTAssertEqual(state.admitNormal(), .alreadyBooted)
        XCTAssertFalse(state.beginProbe(id: UUID()))
    }

    func testStaleSessionCannotContinueOrOverwriteReplacement() {
        let state = KingProbeRuntimeState()
        let first = UUID(), second = UUID()
        XCTAssertTrue(state.beginProbe(id: first))
        state.finishProbe(id: first, phase: .ready, message: "first")
        XCTAssertTrue(state.beginProbe(id: second))
        state.finishProbe(id: first, phase: .continued, message: nil)
        XCTAssertEqual(state.snapshot.sessionID, second)
        XCTAssertEqual(state.snapshot.phase, .preparing)
        XCTAssertTrue(state.snapshot.busy)
        XCTAssertFalse(state.snapshot.booted)
        state.finishProbe(id: second, phase: .ready, message: "second")
        XCTAssertFalse(state.admitContinuation(id: first, expected: .ready))
        XCTAssertTrue(state.admitContinuation(id: second, expected: .ready))
        XCTAssertFalse(state.admitContinuation(id: second, expected: .ready))
    }

    func testGameContinuationRequiresPassedCurrentSession() {
        let state = KingProbeRuntimeState()
        let id = UUID()
        XCTAssertTrue(state.beginProbe(id: id))
        state.finishProbe(id: id, phase: .ready, message: nil)
        XCTAssertFalse(state.admitContinuation(id: id, expected: .passed))
        XCTAssertTrue(state.admitContinuation(id: id, expected: .ready))
        state.finishProbe(id: id, phase: .passed, message: nil)
        XCTAssertTrue(state.admitContinuation(id: id, expected: .passed))
        XCTAssertEqual(state.admitNormal(), .denied)
        state.finishProbe(id: id, phase: .continued, message: nil)
        XCTAssertEqual(state.admitNormal(), .alreadyBooted)
        XCTAssertFalse(state.admitContinuation(id: id, expected: .passed))
    }

    func testFailedGameValidationAllowsRetryButNotNormalStartup() {
        let state = KingProbeRuntimeState()
        let id = UUID()
        XCTAssertTrue(state.beginProbe(id: id))
        state.finishProbe(id: id, phase: .passed, message: nil)
        XCTAssertTrue(state.admitContinuation(id: id, expected: .passed))
        state.finishProbe(id: id, phase: .passed, message: "data refused")
        XCTAssertEqual(state.admitNormal(), .denied)
        XCTAssertTrue(state.admitContinuation(id: id, expected: .passed))
    }

    func testSnapshotsAreIndependentValues() {
        let state = KingProbeRuntimeState()
        let id = UUID()
        XCTAssertTrue(state.beginProbe(id: id))
        let before = state.snapshot
        state.finishProbe(id: id, phase: .ready, message: "saved")
        XCTAssertEqual(before.phase, .preparing)
        XCTAssertTrue(before.busy)
        XCTAssertNil(before.message)
        XCTAssertEqual(state.snapshot.phase, .ready)
        XCTAssertEqual(state.snapshot.message, "saved")
    }

    func testRungIdentitySurvivesReopeningAndRejectsBusyReplacement() {
        let state = KingProbeRuntimeState()
        let first = UUID(), second = UUID()
        XCTAssertEqual(state.snapshot.rung, .leaf)
        XCTAssertTrue(state.beginProbe(id: first, rung: .ctr))
        XCTAssertFalse(state.beginProbe(id: second, rung: .leaf))
        XCTAssertEqual(state.snapshot.rung, .ctr)
        state.finishProbe(id: first, phase: .ready, message: nil)
        XCTAssertEqual(state.snapshot.rung, .ctr)
        XCTAssertTrue(state.beginProbe(id: second))
        XCTAssertEqual(state.snapshot.rung, .leaf)
        XCTAssertEqual(state.snapshot.sessionID, second)
    }

    func testOnlyOneConcurrentNormalOrProbeAdmissionWins() {
        let state = KingProbeRuntimeState()
        let admitted = LockedCount()
        DispatchQueue.concurrentPerform(iterations: 64) { index in
            let accepted = index.isMultiple(of: 2)
                ? state.admitNormal() == .admitted : state.beginProbe(id: UUID())
            if accepted { admitted.increment() }
        }
        XCTAssertEqual(admitted.value, 1)
        XCTAssertTrue(state.snapshot.busy)
    }
}
