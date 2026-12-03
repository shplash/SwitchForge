import XCTest

/// Tests for the stage loop: the order stages run in, what stops the run, and what a
/// cancelled run does.
///
/// **Why this exists.** All of this used to live inside `AppModel.execute`, where the only
/// way to exercise it was to start a real build on a device with a real package. So nothing
/// tested it, and a change to the loop could only be noticed by a person watching the
/// progress bar. The loop now takes the stage bodies as a closure, so these tests drive the
/// same code the app runs with bodies that record what happened.
///
/// The outcome type is local to this file on purpose: the rule being tested is "which
/// outcomes stop the run", and that is supplied by the caller. Using a stand-in keeps these
/// tests independent of what the real stages say.
final class PipelineRunnerTests: XCTestCase {

    /// What a stage did, for the assertions.
    enum Outcome: Equatable {
        case done
        case skipped
        case blocked
        case failed
    }

    /// A stage list of the given length, named "1", "2", ….
    private func stages(_ count: Int) -> [BuildStage] {
        (0..<count).map { index in
            BuildStage(id: "stage\(index)", title: "Stage \(index + 1)", detail: "detail \(index + 1)")
        }
    }

    /// Only `.blocked` and `.failed` stop the run; that is the rule the app supplies.
    private func stopsTheRun(_ outcome: Outcome) -> Bool {
        outcome == .blocked || outcome == .failed
    }

    // MARK: - Order and progression

    func testStagesRunInTheOrderTheyAreGiven() async {
        var ran: [String] = []
        let list = stages(4)

        await PipelineRunner.run(
            stages: list,
            isCancelled: { false },
            stopsTheRun: stopsTheRun,
            body: { stage in
                ran.append(stage.id)
                return .done
            }
        )

        XCTAssertEqual(ran, ["stage0", "stage1", "stage2", "stage3"])
    }

    func testEachStageIsReportedAsItStartsAndFinishes() async {
        var started: [Int] = []
        var finished: [Int] = []

        await PipelineRunner.run(
            stages: stages(3),
            isCancelled: { false },
            onStart: { index, _ in started.append(index) },
            onOutcome: { index, _, _ in finished.append(index) },
            stopsTheRun: stopsTheRun,
            body: { _ in .done }
        )

        XCTAssertEqual(started, [0, 1, 2])
        XCTAssertEqual(finished, [0, 1, 2])
    }

    /// A stage's outcome is kept against its own index, so a later read cannot attribute it
    /// to a neighbour.
    func testAnOutcomeIsRecordedAgainstItsOwnStage() async {
        let run = await PipelineRunner.run(
            stages: stages(3),
            isCancelled: { false },
            stopsTheRun: stopsTheRun,
            body: { stage in stage.id == "stage1" ? .blocked : .done }
        )

        XCTAssertEqual(run.outcomes[0], .done)
        XCTAssertEqual(run.outcomes[1], .blocked)
        XCTAssertNil(run.outcomes[2], "the stage after a blocked one must not have run")
        XCTAssertEqual(run.stoppedAt, 1)
        XCTAssertEqual(run.attempted, 2)
    }

    // MARK: - What stops the run

    /// A blocked stage stops the stages after it: they depend on it, and running them would
    /// produce work built on something that did not happen.
    func testABlockedStagePreventsTheStagesAfterIt() async {
        var ran: [String] = []

        let run = await PipelineRunner.run(
            stages: stages(4),
            isCancelled: { false },
            stopsTheRun: stopsTheRun,
            body: { stage in
                ran.append(stage.id)
                return stage.id == "stage1" ? .blocked : .done
            }
        )

        XCTAssertEqual(ran, ["stage0", "stage1"])
        XCTAssertEqual(run.stoppedAt, 1)
    }

    /// The same for a failure: a fatal outcome is not retried and does not let later stages
    /// pretend to continue.
    func testAFailedStageStopsTheRun() async {
        var ran: [String] = []

        let run = await PipelineRunner.run(
            stages: stages(4),
            isCancelled: { false },
            stopsTheRun: stopsTheRun,
            body: { stage in
                ran.append(stage.id)
                return stage.id == "stage0" ? .failed : .done
            }
        )

        XCTAssertEqual(ran, ["stage0"])
        XCTAssertEqual(run.stoppedAt, 0)
        XCTAssertEqual(run.outcomes.compactMap { $0 }.count, 1)
    }

    func testKingReservationOverflowCannotReachIPAPackaging() async {
        let requiredBytes: UInt64 = 118_177_792
        let reservedBytes: UInt64 = 32 * 1024 * 1024
        let list = [
            BuildStage(id: "link", title: "Link", detail: "Embed the game payload"),
            BuildStage(id: "package", title: "Package", detail: "Write an IPA")
        ]
        var packageRan = false

        let run = await PipelineRunner.run(
            stages: list,
            isCancelled: { false },
            stopsTheRun: stopsTheRun,
            body: { stage in
                if stage.id == "link" {
                    return EmbedPlanner.payloadFitsReservation(
                        payloadBytes: requiredBytes,
                        reservationBytes: reservedBytes
                    ) ? .done : .failed
                }
                packageRan = true
                return .done
            }
        )

        XCTAssertFalse(packageRan)
        XCTAssertEqual(run.outcomes[0], .failed)
        XCTAssertNil(run.outcomes[1])
        XCTAssertEqual(run.stoppedAt, 0)
    }

    /// The stages after a stop are reported as skipped rather than left looking pending,
    /// which on screen would read as a build still in progress.
    func testStagesAfterAStopAreReportedAsSkipped() async {
        var skipped: [Int] = []

        await PipelineRunner.run(
            stages: stages(3),
            isCancelled: { false },
            onSkip: { index, _ in skipped.append(index) },
            stopsTheRun: stopsTheRun,
            body: { _ in .failed }
        )

        XCTAssertEqual(skipped, [1, 2])
    }

    /// `.done` and `.skipped` do not stop anything, which is what lets a stage that has
    /// nothing to do hand over to the next one.
    func testADoneOrSkippedStageLetsTheRunContinue() async {
        var ran: [String] = []

        let run = await PipelineRunner.run(
            stages: stages(3),
            isCancelled: { false },
            stopsTheRun: stopsTheRun,
            body: { stage in
                ran.append(stage.id)
                return stage.id == "stage1" ? .skipped : .done
            }
        )

        XCTAssertEqual(ran.count, 3)
        XCTAssertNil(run.stoppedAt)
        XCTAssertFalse(run.cancelled)
    }

    // MARK: - Cancellation

    /// A run cancelled before it starts does no work at all: no stage body is entered, so
    /// no detached extraction is dispatched.
    func testACancelledRunStartsNoStage() async {
        var ran: [String] = []

        let run = await PipelineRunner.run(
            stages: stages(3),
            isCancelled: { true },
            stopsTheRun: stopsTheRun,
            body: { stage in
                ran.append(stage.id)
                return .done
            }
        )

        XCTAssertTrue(ran.isEmpty, "no stage may start once the build is cancelled")
        XCTAssertTrue(run.cancelled)
        XCTAssertEqual(run.attempted, 0)
        XCTAssertNil(run.stoppedAt)
    }

    /// A cancel that arrives while a stage is running lets that stage finish, then stops the
    /// run before the next one. The stage already running is the one that stops its own
    /// work; this loop can only guarantee nothing new starts.
    func testACancelDuringAStageStopsTheRunAfterIt() async {
        var ran: [String] = []
        var cancelled = false

        let run = await PipelineRunner.run(
            stages: stages(3),
            isCancelled: { cancelled },
            stopsTheRun: stopsTheRun,
            body: { stage in
                ran.append(stage.id)
                // The user stops the build while the first stage is working.
                cancelled = true
                return .done
            }
        )

        XCTAssertEqual(ran, ["stage0"], "the running stage finishes; the next must not start")
        XCTAssertTrue(run.cancelled)
        XCTAssertEqual(run.attempted, 1)
    }

    /// A cancelled run is reported as cancelled even when the stage that was running
    /// succeeded, so the build is not shown as finished.
    func testACancelledRunIsReportedAsCancelledNotFinished() async {
        var cancelled = false

        let run = await PipelineRunner.run(
            stages: stages(2),
            isCancelled: { cancelled },
            stopsTheRun: stopsTheRun,
            body: { _ in
                cancelled = true
                return .done
            }
        )

        XCTAssertTrue(run.cancelled)
        XCTAssertEqual(run.outcomes[0], .done)
        XCTAssertNil(run.outcomes[1])
    }

    /// Cancelling before any stage, with a list of stages, must not be mistaken for a run
    /// that completed nothing and therefore succeeded.
    func testCancellingBeforeTheFirstStageLeavesEveryOutcomeEmpty() async {
        let run = await PipelineRunner.run(
            stages: stages(5),
            isCancelled: { true },
            stopsTheRun: stopsTheRun,
            body: { _ in .done }
        )

        XCTAssertEqual(run.outcomes.compactMap { $0 }.count, 0)
        XCTAssertEqual(run.outcomes.count, 5, "every stage still has a place in the result")
        XCTAssertTrue(run.cancelled)
    }

    // MARK: - Cleanup

    /// An empty stage list is not a crash and not a success: it is a run that did nothing,
    /// which the caller's own rules decide what to do with.
    func testAnEmptyStageListRunsNothingAndDoesNotStop() async {
        let run = await PipelineRunner.run(
            stages: [],
            isCancelled: { false },
            stopsTheRun: stopsTheRun,
            body: { _ in .done }
        )

        XCTAssertTrue(run.outcomes.isEmpty)
        XCTAssertNil(run.stoppedAt)
        XCTAssertFalse(run.cancelled)
        XCTAssertEqual(run.attempted, 0)
    }

    /// Every stage given appears in the result exactly once, run or not, so a caller that
    /// reads the result cannot mistake an unrun stage for a missing one.
    func testTheResultHasOnePlaceForEveryStageGiven() async {
        let run = await PipelineRunner.run(
            stages: stages(6),
            isCancelled: { false },
            stopsTheRun: stopsTheRun,
            body: { stage in stage.id == "stage2" ? .failed : .done }
        )

        XCTAssertEqual(run.outcomes.count, 6)
        XCTAssertEqual(run.outcomes[2], .failed)
        XCTAssertEqual(run.outcomes.prefix(2).compactMap { $0 }.count, 2)
        XCTAssertEqual(run.outcomes.dropFirst(3).compactMap { $0 }.count, 0)
    }
}
