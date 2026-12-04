import Foundation

enum KingProbeRung: Int32 {
    case leaf = 1
    case ctr = 2

    var moduleName: String { self == .leaf ? "subsdk1" : "sdk" }
    var buildID: String {
        self == .leaf ? "ab62fe8edd07a6a293f885d54359e559" : "0023a1b06130cd795f7bc4613772af0a"
    }
    var continuationDescription: String {
        self == .leaf
            ? "Calls only the checked King function at subsdk1 + 0x336c50, then saves Stage B. It does not start dm_main or the game."
            : "Calls the signed, isolated SDK +0x13bb64 arithmetic thunk through a generated rewrite stub and CTR gate. Checks result 64 and register, SP and LR canaries; no cache-maintenance instructions or SDK startup run."
    }
}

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
        var execute: () throws -> Bool
        var stageB: () throws -> Void
        var validateGame: () throws -> Void
        var launchGame: () -> Void
    }

    let id: UUID
    private let operations: Operations
    private(set) var phase = Phase.idle
    private(set) var message: String?

    init(id: UUID = UUID(), operations: Operations) {
        self.id = id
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
        do {
            let passed = try operations.execute()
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

final class KingProbeRuntimeState {
    struct Snapshot {
        let booted: Bool
        let busy: Bool
        let sessionID: UUID?
        let rung: KingProbeRung
        let phase: KingProbeSession.Phase
        let message: String?
    }

    enum NormalAdmission: Equatable {
        case admitted
        case alreadyBooted
        case denied
    }

    private let lock = NSLock()
    private var booted = false
    private var busy = false
    private var diagnostic = false
    private var sessionID: UUID?
    private var rung = KingProbeRung.leaf
    private var phase = KingProbeSession.Phase.idle
    private var message: String?

    var snapshot: Snapshot {
        locked { Snapshot(booted: booted, busy: busy, sessionID: sessionID, rung: rung, phase: phase, message: message) }
    }

    func admitNormal() -> NormalAdmission {
        locked {
            if booted { return .alreadyBooted }
            guard !busy && !diagnostic else { return .denied }
            busy = true
            return .admitted
        }
    }

    func finishNormal(success: Bool, message: String?) {
        locked {
            booted = success
            busy = false
            self.message = message
        }
    }

    func beginProbe(id: UUID, rung: KingProbeRung = .leaf) -> Bool {
        locked {
            guard !booted && !busy else { return false }
            diagnostic = true
            busy = true
            sessionID = id
            self.rung = rung
            phase = .preparing
            message = nil
            return true
        }
    }

    func admitContinuation(id: UUID, expected: KingProbeSession.Phase) -> Bool {
        locked {
            guard !booted && !busy && sessionID == id && phase == expected else { return false }
            busy = true
            if expected == .ready { phase = .executing }
            return true
        }
    }

    func finishProbe(id: UUID, phase: KingProbeSession.Phase, message: String?) {
        locked {
            guard sessionID == id else { return }
            self.phase = phase
            self.message = message
            booted = phase == .continued
            busy = false
        }
    }

    func setMessage(_ message: String?) {
        locked { self.message = message }
    }

    private func locked<T>(_ action: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return action()
    }
}
