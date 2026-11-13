import Foundation

/// A cancellation signal that actually reaches the work.
///
/// **Why this exists.** The pipeline dispatches extraction to `Task.detached` so a
/// multi-gigabyte decrypt does not run on the main actor. A detached task does not
/// inherit its parent's cancellation, so `Task.isCancelled` inside the extraction is
/// always false and `Task.cancel()` on the parent stops nothing. `AppModel.cancelBuild`
/// cancelled the task, cleared the reference and told the user the build had stopped,
/// while the detached work went on reading the disc and writing files.
///
/// So the signal is passed as an ordinary object instead of relying on task context:
/// the caller sets it, and the code doing the work asks it. That works across
/// `Task.detached`, across a `nonisolated` function, and from a synchronous loop.
///
/// The flag is a lock-protected `Bool` rather than an `actor` because the question is
/// asked inside tight synchronous loops — between blocks of a decrypt, between files of
/// an extraction — and `await` in those places would restructure the callers for no
/// benefit. It is `Sendable` because the lock makes it safe to share.
final class CancellationToken: @unchecked Sendable {

    private let lock = NSLock()
    private var cancelled = false
    /// Where the work had got to when it was stopped, for the message the user sees.
    /// Only ever a description: never key material, never file contents.
    private var reason: String?

    init() {}

    /// A token that is already cancelled, for a run that never started.
    static func cancelled(_ reason: String) -> CancellationToken {
        let token = CancellationToken()
        token.cancel(reason)
        return token
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    /// What the work was doing when it stopped, if it said.
    var cancellationReason: String? {
        lock.lock()
        defer { lock.unlock() }
        return reason
    }

    /// Sets the flag. Calling it twice is harmless, and the first reason is kept.
    func cancel(_ reason: String? = nil) {
        lock.lock()
        defer { lock.unlock() }
        if !cancelled {
            cancelled = true
            self.reason = reason
        }
    }

    /// Throws when cancelled, so a loop can stop at a checkpoint with one call.
    func check() throws {
        if isCancelled { throw CancellationError() }
    }
}
