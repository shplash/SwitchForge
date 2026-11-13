import Foundation

/// Runs a build's stages in order: the one place that decides what happens between them.
///
/// **Why this exists.** The order, the rule that a blocked or failed stage stops the
/// stages after it, and the cancellation checkpoints all lived inside
/// `AppModel.execute`. The only way to exercise them was to start a real build on a
/// device with a real package, so nothing tested them and a change to the loop could
/// only be caught by a person noticing the progress bar was wrong.
///
/// The stage bodies are passed in, so this holds no stage logic of its own and the
/// stages are untouched: the tests drive it with closures that record what ran, and the
/// app drives it with `BuildPipeline.run`. Same loop either way, which is the point.
enum PipelineRunner {

    /// What a run did, stage by stage.
    struct Run<Outcome> {
        /// One entry per stage given to the run, in order. `nil` means that stage never
        /// ran — it was never started because the run had already stopped.
        var outcomes: [Outcome?]
        /// The first stage whose outcome stopped the run, if any.
        var stoppedAt: Int?
        /// True when a checkpoint stopped the run before a stage could start.
        var cancelled: Bool

        /// How many stages were given the chance to run.
        var attempted: Int { outcomes.compactMap { $0 }.count }
    }

    /// Runs `stages` in order and reports each one as it happens.
    ///
    /// - `isCancelled` is asked **before** each stage. A stage dispatches its real work
    ///   to a detached task, which this loop cannot stop, so what it can guarantee is
    ///   that no *later* stage starts and that the caller is told the run was stopped
    ///   rather than failed. Stopping work already running is the stage's own job,
    ///   through `CancellationToken`.
    /// - `onStart`, `onSkip` and `onOutcome` are where the caller keeps its own record.
    ///   They are callbacks rather than a log returned at the end so a stage's progress
    ///   reaches the screen while the build is still running.
    /// - `stopsTheRun` is the caller's rule about which outcomes end the run, so this
    ///   does not have to restate what a stage is allowed to say.
    @MainActor
    @discardableResult
    static func run<Outcome>(
        stages: [BuildStage],
        isCancelled: () -> Bool,
        onStart: (Int, BuildStage) -> Void = { _, _ in },
        onSkip: (Int, BuildStage) -> Void = { _, _ in },
        onOutcome: (Int, BuildStage, Outcome) -> Void = { _, _, _ in },
        stopsTheRun: (Outcome) -> Bool,
        body: (BuildStage) async -> Outcome
    ) async -> Run<Outcome> {
        var outcomes = [Outcome?](repeating: nil, count: stages.count)
        var stoppedAt: Int?
        var cancelled = false

        for (index, stage) in stages.enumerated() {
            if isCancelled() {
                cancelled = true
                break
            }
            // A stage that stopped the run leaves the rest unrun. They are reported as
            // skipped rather than left looking pending forever, which would read as a
            // build that is still going.
            if stoppedAt != nil {
                onSkip(index, stage)
                continue
            }
            onStart(index, stage)
            let outcome = await body(stage)
            outcomes[index] = outcome
            onOutcome(index, stage, outcome)
            if stopsTheRun(outcome) { stoppedAt = index }
        }

        return Run(outcomes: outcomes, stoppedAt: stoppedAt, cancelled: cancelled)
    }
}
