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

    private static var booted = false
    private static var indexMessage: String?

    static func prepare() -> Bool {
        if booted { return true }
        if king_diagnostic_should_block() != 0 {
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
        indexMessage = nil
        booted = dm_ios_main() != 0
        return booted
    }

    /// Validates the embedded module index, reserved section hashes, gate count,
    /// and module identities. Normal Play also requires matching RomFS data;
    /// the diagnostic path validates only the signed code and its manifest.
    static func validate(game manifest: InstalledGameManifest, includeGameData: Bool) -> Bool {
        var version: UInt32 = 0
        var moduleCount: UInt32 = 0
        var gateCount: UInt32 = 0
        if let error = sf_loaded_module_index_summary(&version, &moduleCount, &gateCount) {
            indexMessage = String(cString: error)
            return false
        }
        if version != 3 {
            indexMessage = "The executable contains no v3 module index, so the game build cannot be mapped."
            return false
        }

        var rows = [SFLoadedModuleSnapshot](repeating: SFLoadedModuleSnapshot(), count: 64)
        var snapshotCount: UInt32 = 0
        var snapshotGates: UInt32 = 0
        if let error = sf_loaded_module_snapshot(&rows, UInt32(rows.count), &snapshotCount, &snapshotGates) {
            indexMessage = String(cString: error)
            return false
        }
        if Int(snapshotCount) != manifest.modules.count {
            indexMessage = "The embedded module count (\(snapshotCount)) does not match the manifest (\(manifest.modules.count))."
            return false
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
                indexMessage = "Module \(i) name mismatch: embedded '\(name)', manifest '\(expected.name)'."
                return false
            }
            if buildID.caseInsensitiveCompare(expected.buildID) != .orderedSame {
                indexMessage = "Module \(name) build ID mismatch: embedded '\(buildID)', manifest '\(expected.buildID)'."
                return false
            }
        }
        if Int(snapshotGates) != Int(manifest.gateCount) {
            indexMessage = "Gate count mismatch: embedded \(snapshotGates), manifest \(manifest.gateCount)."
            return false
        }

        var codeLength: UInt64 = 0
        guard let codeBytes = sf_loaded_module_code_bytes(&codeLength), codeLength > 0 else {
            indexMessage = "The embedded code section could not be read."
            return false
        }
        let codeHash = SHA256.hash(data: Data(bytes: codeBytes, count: Int(codeLength)))
            .map { String(format: "%02x", $0) }.joined()
        if codeHash.lowercased() != manifest.codeSHA256.lowercased() {
            indexMessage = "Code section SHA-256 does not match the installed build manifest."
            return false
        }

        var gateLength: UInt64 = 0
        guard let gateBytes = sf_loaded_module_gate_bytes(&gateLength), gateLength > 0 else {
            indexMessage = "The embedded gate section could not be read."
            return false
        }
        let gateHash = SHA256.hash(data: Data(bytes: gateBytes, count: Int(gateLength)))
            .map { String(format: "%02x", $0) }.joined()
        if gateHash.lowercased() != manifest.gateSHA256.lowercased() {
            indexMessage = "Gate section SHA-256 does not match the installed build manifest."
            return false
        }

        if includeGameData {
            let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let romfsURL = documents.appendingPathComponent(RomFSIdentity.hostImageName)
            do {
                let matches = try InstalledGameManifest.imageMatches(romfsURL, expectedIdentity: manifest.romFSIdentity)
                if !matches {
                    indexMessage = "The game data image does not match the installed build's RomFS identity."
                    return false
                }
            } catch {
                indexMessage = "The game data image could not be verified: \(error.localizedDescription)"
                return false
            }
        }
        indexMessage = nil
        return true
    }

    static func prepare(game manifest: InstalledGameManifest) -> Bool {
        if booted { return true }
        let enableURL = kingProbeURL.deletingLastPathComponent().appendingPathComponent("king-probe.enable")
        let diagnosticEnabled = ProcessInfo.processInfo.environment["DM_KING_PROBE"] == "1"
            || FileManager.default.fileExists(atPath: enableURL.path)
        if diagnosticEnabled || king_diagnostic_should_block() != 0 {
            indexMessage = "King diagnostic mode is enabled. Use Run King probe, then the explicit Continue controls."
            return false
        }
        guard validate(game: manifest, includeGameData: true) else { return false }
        booted = dm_ios_prepare_game() != 0
        return booted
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

    static var kingProbePhase: KingProbeSession.Phase { probeSession?.phase ?? .idle }

    static func beginKingProbe(game manifest: InstalledGameManifest) async -> Bool {
        await performProbe {
            guard !booted else {
                indexMessage = "Restart the app before probing: normal game startup was already prepared."
                return false
            }
            let documents = kingProbeURL.deletingLastPathComponent()
            var result = KingProbeResult()
            let session = KingProbeSession(operations: .init(
                block: { king_diagnostic_set_block(1) },
                prepare: {
                    try Data().write(to: documents.appendingPathComponent("king-probe.enable"), options: .atomic)
                    guard manifest.modules.contains(where: {
                        $0.name == "subsdk1" && $0.buildID.lowercased() == "ab62fe8edd07a6a293f885d54359e559"
                    }) else {
                        throw ProbeFailure(reason: "This installed build does not contain the expected King subsdk1 build.")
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
                    dm_king_probe_precall(1, &result)
                    guard dm_king_probe_write_report(&result, kingProbeURL.path, 0) == 1 else {
                        throw ProbeFailure(reason: "Stage A could not be written and synced. The guest function was not called.")
                    }
                },
                execute: {
                    // Execute the mapped guest function only after explicit Continue and pre-call checks.
                    dm_king_probe_execute(&result)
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
                    guard dm_ios_prepare_game() != 0 else {
                        throw ProbeFailure(reason: "Normal game startup requires matching game files.")
                    }
                    try Data().write(to: documents.appendingPathComponent("king-probe-continue"), options: .atomic)
                },
                launchGame: {
                    // Release only after a passing probe, durable Stage B, full validation and explicit Continue.
                    king_diagnostic_set_complete(1)
                    booted = true
                }
            ))
            probeSession = session
            let ready = session.begin()
            indexMessage = session.message
            return ready
        }
    }

    static func continueKingProbe() async -> Bool {
        await performProbe {
            guard let session = probeSession else { return false }
            let passed = session.continueProbe()
            indexMessage = session.message
            return passed
        }
    }

    static func continueAfterKingProbe() async -> Bool {
        await performProbe {
            guard let session = probeSession else { return false }
            let continued = session.continueGame()
            indexMessage = session.message
            return continued
        }
    }

    private static func performProbe(_ action: @escaping () -> Bool) async -> Bool {
        await withCheckedContinuation { continuation in
            probeQueue.async { continuation.resume(returning: action()) }
        }
    }

    static var gameFilesMessage: String? {
        if let indexMessage { return indexMessage }
        guard booted == false, let text = front_ios_boot_message() else { return nil }
        return String(cString: text)
    }
}
