import SwiftUI
import UIKit
import CryptoKit

/// The NxNative runtime's own root view: the game picture and the touch gamepad, with the
/// settings screen (Launcher.swift) over it until Play, and the in-game menu on the pad.
struct HostRuntimeView: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> UIViewController { front_ios_root() }
    func updateUIViewController(_ controller: UIViewController, context: Context) {}
}

/// What has to happen before the runtime's root view appears: `dm_ios_main` is the boot half
/// of upstream's `main.m` (directories, log, environment, module preload), split out of `main`
/// so a SwiftUI app provides the entry point instead of a second `UIApplicationMain`.
///
/// It runs on Play and not at launch: it looks for the game's files, so a link this app has
/// not made yet — a build that finishes after launch — is found by the next Play, and a build
/// that publishes nothing leaves the reason for the player rather than a dead screen.
enum HostRuntime {
    /// The King probe function offset within subsdk1 (matches the C definition in
    /// EmbeddedModules.c).
    private static let KING_PROBE_FUNCTION_OFFSET: UInt64 = 0x336c50

    private static let runtimeState = KingProbeRuntimeState()
    private static var indexMessage: String? {
        get { runtimeState.snapshot.message }
        set { runtimeState.setMessage(newValue) }
    }

    static func prepare() async -> Bool {
        await performNormal {
            if diagnosticEnabled || king_diagnostic_should_block() != 0 {
                indexMessage = "King diagnostic mode blocks normal startup until explicit Continue."
                return false
            }
            var version: UInt32 = 0
            var moduleCount: UInt32 = 0
            var gateCount: UInt32 = 0
            if let error = sf_loaded_module_index_summary(&version, &moduleCount, &gateCount) {
                indexMessage = String(cString: error)
                return false
            }
            if version != 0 && version != 3 {
                indexMessage = "The executable contains \(moduleCount) indexed game module(s) in index version "
                    + "\(version), which this build cannot map for play."
                return false
            }
            if version == 3 {
                var rows = [SFLoadedModuleSnapshot](repeating: SFLoadedModuleSnapshot(), count: 64)
                if let error = sf_loaded_module_snapshot(&rows, UInt32(rows.count), &moduleCount, &gateCount) {
                    indexMessage = String(cString: error)
                    return false
                }
                for var row in rows.prefix(Int(moduleCount)) {
                    let buildID = withUnsafeBytes(of: &row.buildID) { buffer -> String in
                        guard let base = buffer.baseAddress else { return "" }
                        return String(cString: base.assumingMemoryBound(to: CChar.self))
                    }
                    if KingX18Safety.requiresQuarantine(buildID: buildID) {
                        indexMessage = KingX18Safety.refusal
                        return false
                    }
                }
            }
            indexMessage = nil
            return dm_ios_main() != 0
        }
    }

    /// Validates the embedded module index, reserved section hashes, gate count,
    /// and module identities. Normal Play also requires matching RomFS data;
    /// the diagnostic path validates only the signed code and its manifest.
    private static func validate(game manifest: InstalledGameManifest, includeGameData: Bool) -> Bool {
        let error = validationError(game: manifest, includeGameData: includeGameData)
        indexMessage = error
        return error == nil
    }

    private static func validationError(game manifest: InstalledGameManifest, includeGameData: Bool) -> String? {
        do { try manifest.validate() }
        catch { return error.localizedDescription }
        if includeGameData && manifest.modules.contains(where: {
            KingX18Safety.requiresQuarantine(buildID: $0.buildID)
        }) {
            return KingX18Safety.refusal
        }
        var version: UInt32 = 0
        var moduleCount: UInt32 = 0
        var gateCount: UInt32 = 0
        if let error = sf_loaded_module_index_summary(&version, &moduleCount, &gateCount) {
            return String(cString: error)
        }
        if version != 3 {
            return "The executable contains no v3 module index, so the game build cannot be mapped."
        }

        var rows = [SFLoadedModuleSnapshot](repeating: SFLoadedModuleSnapshot(), count: 64)
        var snapshotCount: UInt32 = 0
        var snapshotGates: UInt32 = 0
        if let error = sf_loaded_module_snapshot(&rows, UInt32(rows.count), &snapshotCount, &snapshotGates) {
            return String(cString: error)
        }
        if Int(snapshotCount) != manifest.modules.count {
            return "The embedded module count (\(snapshotCount)) does not match the manifest (\(manifest.modules.count))."
        }
        for i in 0..<Int(snapshotCount) {
            var row = rows[i]
            let name = withUnsafeBytes(of: &row.name) { buffer -> String in
                guard let base = buffer.baseAddress else { return "" }
                return String(cString: base.assumingMemoryBound(to: CChar.self))
            }
            let buildID = withUnsafeBytes(of: &row.buildID) { buffer -> String in
                guard let base = buffer.baseAddress else { return "" }
                return String(cString: base.assumingMemoryBound(to: CChar.self))
            }
            let expected = manifest.modules[i]
            if name != expected.name {
                return "Module \(i) name mismatch: embedded '\(name)', manifest '\(expected.name)'."
            }
            if buildID.caseInsensitiveCompare(expected.buildID) != .orderedSame {
                return "Module \(name) build ID mismatch: embedded '\(buildID)', manifest '\(expected.buildID)'."
            }
        }
        if Int(snapshotGates) != Int(manifest.gateCount) {
            return "Gate count mismatch: embedded \(snapshotGates), manifest \(manifest.gateCount)."
        }

        var codeLength: UInt64 = 0
        guard let codeBytes = sf_loaded_module_code_bytes(&codeLength), codeLength > 0 else {
            return "The embedded code section could not be read."
        }
        let codeHash = SHA256.hash(data: Data(bytes: codeBytes, count: Int(codeLength)))
            .map { String(format: "%02x", $0) }.joined()
        if codeHash.lowercased() != manifest.codeSHA256.lowercased() {
            return "Code section SHA-256 does not match the installed build manifest."
        }

        var gateLength: UInt64 = 0
        guard let gateBytes = sf_loaded_module_gate_bytes(&gateLength), gateLength > 0 else {
            return "The embedded gate section could not be read."
        }
        let gateHash = SHA256.hash(data: Data(bytes: gateBytes, count: Int(gateLength)))
            .map { String(format: "%02x", $0) }.joined()
        if gateHash.lowercased() != manifest.gateSHA256.lowercased() {
            return "Gate section SHA-256 does not match the installed build manifest."
        }

        if includeGameData {
            let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let romfsURL = documents.appendingPathComponent(RomFSIdentity.hostImageName)
            do {
                let matches = try InstalledGameManifest.imageMatches(romfsURL, expectedIdentity: manifest.romFSIdentity)
                if !matches {
                    return "The game data image does not match the installed build's RomFS identity."
                }
            } catch {
                return "The game data image could not be verified: \(error.localizedDescription)"
            }
        }
        return nil
    }

    static func prepare(game manifest: InstalledGameManifest) async -> Bool {
        await performNormal {
            if diagnosticEnabled || king_diagnostic_should_block() != 0 {
                indexMessage = "King diagnostic mode is enabled. Use Run King probe, then the explicit Continue controls."
                return false
            }
            guard validate(game: manifest, includeGameData: true) else { return false }
            return prepareValidatedGame()
        }
    }

    private static var diagnosticEnabled: Bool {
        let enableURL = kingProbeURL.deletingLastPathComponent().appendingPathComponent("king-probe.enable")
        return ProcessInfo.processInfo.environment["DM_KING_PROBE"] == "1"
            || FileManager.default.fileExists(atPath: enableURL.path)
    }

    private static func prepareValidatedGame() -> Bool {
        let image = kingProbeURL.deletingLastPathComponent().appendingPathComponent(RomFSIdentity.hostImageName)
        return image.path.withCString { dm_ios_prepare_game_at_path($0) != 0 }
    }

    enum InstalledStatus: String {
        case verified = "King code embedded and verified"
        case baseApp = "base app only"
        case manifestMismatch = "manifest mismatch"
    }

    struct InstalledVerification {
        let gameID: UUID
        let status: InstalledStatus
        let message: String?
    }

    static func installedVerification(gameID: UUID, manifest: InstalledGameManifest?) async -> InstalledVerification {
        await performWork {
            func verdict(_ status: InstalledStatus, _ message: String? = nil) -> InstalledVerification {
                InstalledVerification(gameID: gameID, status: status, message: message)
            }
            var version: UInt32 = 0
            var modules: UInt32 = 0
            var gates: UInt32 = 0
            if let error = sf_loaded_module_index_summary(&version, &modules, &gates) {
                return verdict(.manifestMismatch, String(cString: error))
            }
            if version == 0 && manifest == nil {
                let path = Bundle.main.bundleURL.appendingPathComponent(InstalledGameManifest.fileName).path
                return FileManager.default.fileExists(atPath: path)
                    ? verdict(.manifestMismatch, "The installed manifest could not be loaded.")
                    : verdict(.baseApp)
            }
            guard let manifest, manifest.gameID == gameID else {
                return verdict(.manifestMismatch, "No installed manifest associates these modules with this game.")
            }
            guard manifest.modules.contains(where: {
                $0.name == "subsdk1" && $0.buildID.lowercased() == "ab62fe8edd07a6a293f885d54359e559"
            }) else {
                return verdict(.manifestMismatch, "The installed modules do not identify the expected King build.")
            }
            if let error = validationError(game: manifest, includeGameData: false) {
                return verdict(.manifestMismatch, error)
            }
            return verdict(.verified)
        }
    }

    private static let probeQueue = DispatchQueue(label: "com.shplash.switchforge.king-probe")
    private static var probeSession: KingProbeSession?

    private struct ProbeFailure: LocalizedError {
        let reason: String
        var errorDescription: String? { reason }
    }

    static var kingProbeURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("king-probe.txt")
    }

    static var kingProbeSnapshot: KingProbeRuntimeState.Snapshot { runtimeState.snapshot }

    static func beginKingProbe(game manifest: InstalledGameManifest, sessionID: UUID,
                               rung: KingProbeRung = .leaf) async -> Bool {
        guard runtimeState.beginProbe(id: sessionID, rung: rung) else { return false }
        king_diagnostic_set_block(1)
        return await performWork {
            let documents = kingProbeURL.deletingLastPathComponent()
            var result = KingProbeResult()
            let session = KingProbeSession(id: sessionID, operations: .init(
                block: { king_diagnostic_set_block(1) },
                prepare: {
                    try Data().write(to: documents.appendingPathComponent("king-probe.enable"), options: .atomic)
                    guard manifest.modules.contains(where: {
                        $0.name == rung.moduleName && $0.buildID.lowercased() == rung.buildID
                    }) else {
                        throw ProbeFailure(reason: "This installed build does not contain the expected King \(rung.moduleName) build for rung \(rung.rawValue).")
                    }
                    guard validate(game: manifest, includeGameData: false) else {
                        throw ProbeFailure(reason: indexMessage ?? "The embedded game code could not be verified.")
                    }
                    // Initialise the host environment and start module preload without game data.
                    guard dm_ios_main() != 0 else {
                        throw ProbeFailure(reason: "Host environment initialisation failed.")
                    }
                    // Wait for module preloading to complete before probing.
                    let preloadRC = dm_host_preload_wait()
                    guard preloadRC == 1 else {
                        throw ProbeFailure(reason: "Module preload did not complete (rc=\(preloadRC)).")
                    }
                },
                stageA: {
                    // Stage A: validate and persist before any guest call; then wait for Continue.
                    dm_king_probe_precall_rung(1, rung.rawValue, &result)
                    let info = Bundle.main.infoDictionary ?? [:]
                    dm_king_probe_set_metadata(&result,
                        info["CFBundleShortVersionString"] as? String ?? "not provided by bundle",
                        info["CFBundleVersion"] as? String ?? "not provided by bundle",
                        Diagnostics.deviceModel(), ProcessInfo.processInfo.operatingSystemVersionString,
                        "arm64")
                    guard dm_king_probe_write_report(&result, kingProbeURL.path, 0) == 1 else {
                        throw ProbeFailure(reason: "Stage A could not be written and synced. The guest function was not called.")
                    }
                },
                execute: {
                    // Execute the mapped guest function only after explicit Continue and pre-call checks.
                    let persisted = kingProbeURL.path.withCString { dm_king_probe_execute(&result, $0) }
                    guard persisted == 1 else {
                        throw ProbeFailure(reason: "The saved Stage A or refreshed pre-call checks are invalid. The guest function was not called.")
                    }
                    dm_king_probe_finalize(&result)
                    return result.overall == 1
                },
                stageB: {
                    // Stage B: append post-call result and synchronise to disk.
                    guard dm_king_probe_write_report(&result, kingProbeURL.path, 1) == 1 else {
                        throw ProbeFailure(reason: "Stage B could not be written and synced.")
                    }
                },
                validateGame: {
                    guard validate(game: manifest, includeGameData: true) else {
                        throw ProbeFailure(reason: indexMessage ?? "The game data could not be verified.")
                    }
                    guard prepareValidatedGame() else {
                        throw ProbeFailure(reason: "Normal game startup requires matching game files.")
                    }
                    try Data().write(to: documents.appendingPathComponent("king-probe-continue"), options: .atomic)
                },
                launchGame: {
                    // Release only after a passing probe, durable Stage B, full validation and explicit Continue.
                    king_diagnostic_set_complete(1)
                }
            ))
            probeSession = session
            let ready = session.begin()
            runtimeState.finishProbe(id: session.id, phase: session.phase, message: session.message)
            return ready
        }
    }

    static func continueKingProbe(sessionID: UUID) async -> Bool {
        guard runtimeState.admitContinuation(id: sessionID, expected: .ready) else { return false }
        return await performWork {
            guard let session = probeSession, session.id == sessionID else {
                runtimeState.finishProbe(id: sessionID, phase: .failed, message: "The diagnostic session is no longer available.")
                return false
            }
            let passed = session.continueProbe()
            runtimeState.finishProbe(id: session.id, phase: session.phase, message: session.message)
            return passed
        }
    }

    static func continueAfterKingProbe(sessionID: UUID) async -> Bool {
        guard runtimeState.admitContinuation(id: sessionID, expected: .passed) else { return false }
        return await performWork {
            guard let session = probeSession, session.id == sessionID else {
                runtimeState.finishProbe(id: sessionID, phase: .failed, message: "The diagnostic session is no longer available.")
                return false
            }
            let continued = session.continueGame()
            runtimeState.finishProbe(id: session.id, phase: session.phase, message: session.message)
            return continued
        }
    }

    private static func performNormal(_ action: @escaping () -> Bool) async -> Bool {
        switch runtimeState.admitNormal() {
        case .alreadyBooted: return true
        case .denied: return false
        case .admitted: break
        }
        return await performWork {
            let success = action()
            var message = indexMessage
            if !success && message == nil, let text = front_ios_boot_message() {
                message = String(cString: text)
            }
            runtimeState.finishNormal(success: success, message: message)
            return success
        }
    }

    private static func performWork<T>(_ action: @escaping () -> T) async -> T {
        await withCheckedContinuation { continuation in
            probeQueue.async { continuation.resume(returning: action()) }
        }
    }

    static var gameFilesMessage: String? { runtimeState.snapshot.message }
}
