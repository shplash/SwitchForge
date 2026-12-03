import Foundation

final class KingProbeSession {
    enum Phase: Equatable {
        case idle
        case preparing
        case ready
        case executing
        case passed
        case failed
        case continued
    }

    struct Operations {
        var block: () -> Void
        var prepare: () throws -> Void
        var stageA: () throws -> Void
        var execute: () -> Bool
        var stageB: () throws -> Void
        var validateGame: () throws -> Void
        var launchGame: () -> Void
    }

    private let operations: Operations
    private(set) var phase = Phase.idle
    private(set) var message: String?

    init(operations: Operations) {
        self.operations = operations
    }

    @discardableResult
    func begin() -> Bool {
        guard phase == .idle else { return false }
        operations.block()
        phase = .preparing
        do {
            try operations.prepare()
            try operations.stageA()
            phase = .ready
            message = "Stage A is saved and synced. No guest function has been called. Tap Continue probe to call only the checked King function."
            return true
        } catch {
            fail(error)
            return false
        }
    }

    @discardableResult
    func continueProbe() -> Bool {
        guard phase == .ready else { return false }
        phase = .executing
        let passed = operations.execute()
        do {
            try operations.stageB()
            phase = passed ? .passed : .failed
            message = passed
                ? "Stage B is saved and synced. The King probe passed. Normal guest execution remains blocked."
                : "Stage B is saved and synced. The King probe failed. Normal guest execution remains blocked."
            return passed
        } catch {
            fail(error)
            return false
        }
    }

    @discardableResult
    func continueGame() -> Bool {
        guard phase == .passed else { return false }
        do {
            try operations.validateGame()
            phase = .continued
            operations.launchGame()
            message = nil
            return true
        } catch {
            message = "\(error.localizedDescription) Normal guest execution remains blocked."
            return false
        }
    }

    private func fail(_ error: Error) {
        phase = .failed
        message = "\(error.localizedDescription) Guest execution remains blocked."
    }
}
