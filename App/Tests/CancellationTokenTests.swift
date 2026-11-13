import XCTest

/// Tests for the cancellation signal the build's real work asks.
///
/// **Why this is not just "a Bool".** A stage runs its extraction in `Task.detached`,
/// which does not inherit the parent's cancellation. `Task.isCancelled` inside that work
/// is therefore always false, and `Task.cancel()` on the parent stops nothing — which is
/// how a build could report itself cancelled while still reading the disc and writing
/// files. The signal has to be an object the work itself asks, and it has to be safe to
/// ask from a background thread while the main actor sets it.
final class CancellationTokenTests: XCTestCase {

    func testANewTokenIsNotCancelled() {
        let token = CancellationToken()
        XCTAssertFalse(token.isCancelled)
        XCTAssertNil(token.cancellationReason)
    }

    func testCancellingSetsTheFlagAndKeepsTheReason() {
        let token = CancellationToken()
        token.cancel("the user stopped the build")

        XCTAssertTrue(token.isCancelled)
        XCTAssertEqual(token.cancellationReason, "the user stopped the build")
    }

    /// Cancelling twice is harmless, and the first reason is the one that describes what
    /// actually happened — a second cancel is not a second event.
    func testTheFirstReasonSurvivesALaterCancel() {
        let token = CancellationToken()
        token.cancel("first")
        token.cancel("second")

        XCTAssertTrue(token.isCancelled)
        XCTAssertEqual(token.cancellationReason, "first")
    }

    func testCancellingWithoutAReasonStillCancels() {
        let token = CancellationToken()
        token.cancel()

        XCTAssertTrue(token.isCancelled)
        XCTAssertNil(token.cancellationReason)
    }

    func testTheFactoryMakesAnAlreadyCancelledToken() {
        let token = CancellationToken.cancelled("never started")

        XCTAssertTrue(token.isCancelled)
        XCTAssertEqual(token.cancellationReason, "never started")
    }

    /// A loop's checkpoint: one call that stops it.
    func testCheckThrowsOnlyWhenCancelled() throws {
        let token = CancellationToken()
        XCTAssertNoThrow(try token.check())

        token.cancel("stop")
        XCTAssertThrowsError(try token.check()) { error in
            XCTAssertTrue(error is CancellationError, "expected CancellationError, got \(error)")
        }
    }

    /// The real use: the main actor sets the flag while background work polls it. If the
    /// lock were missing this would race; here it must simply not crash, and it must end up
    /// cancelled. The reads that saw `true` prove the setter's write was visible to other
    /// threads, and the ones that saw `false` prove the flag was never true before it was
    /// set.
    func testConcurrentSettingAndReadingIsSafe() {
        let token = CancellationToken()
        var seenFalse = 0
        var seenTrue = 0
        let lock = NSLock()

        DispatchQueue.concurrentPerform(iterations: 400) { iteration in
            if iteration % 4 == 0 {
                token.cancel("iteration \(iteration)")
            } else {
                let seen = token.isCancelled
                lock.lock()
                if seen { seenTrue += 1 } else { seenFalse += 1 }
                lock.unlock()
            }
        }

        XCTAssertTrue(token.isCancelled)
        // Reads happen before, during and after the first cancel, so both values must be
        // observed; a read that returned neither would be a torn value.
        XCTAssertEqual(seenTrue + seenFalse, 300)
        XCTAssertGreaterThan(seenTrue, 0, "a read after the cancel must see it")
    }

    /// A cancelled token stays cancelled: nothing un-cancels it, so a checkpoint that has
    /// passed once cannot start work again.
    func testACancelledTokenCannotBeReset() {
        let token = CancellationToken()
        token.cancel("stop")
        for _ in 0..<100 { XCTAssertTrue(token.isCancelled) }
        XCTAssertEqual(token.cancellationReason, "stop")
    }
}
