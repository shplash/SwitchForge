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
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]

        // Determine whether King diagnostic mode is opted in.
        // Accepted sources: DM_KING_PROBE=1 in the process environment, or
        // Documents/king-probe.enable marker file (usable on sideloaded iPhone
        // where arbitrary launch environment variables cannot be set).
        let enableURL = documents.appendingPathComponent("king-probe.enable")
        let enableMarker = FileManager.default.fileExists(atPath: enableURL.path)
        let diagnosticEnabled = ProcessInfo.processInfo.environment["DM_KING_PROBE"] == "1" || enableMarker
        if diagnosticEnabled { king_diagnostic_set_block(1) }
        guard validate(game: manifest, includeGameData: !diagnosticEnabled) else { return false }

        if diagnosticEnabled {
            // Block front_ios_boot() from starting dm_main() until the diagnostic
            // completes or is cleared. This prevents UIKit from independently
            // launching the guest while we are probing.
            king_diagnostic_set_block(1)

            // Initialise the host environment (boot_env starts the preload thread
            // in the background). dm_ios_main() is idempotent; calling it here
            // ensures preload is running before we wait for it.
            let bootOk = dm_ios_main() != 0
            if !bootOk {
                indexMessage = "Host environment initialisation failed. Guest execution remains blocked."
                return false
            }

            // Wait for module preloading to complete before probing.
            let preloadRc = dm_host_preload_wait()
            if preloadRc != 1 {
                indexMessage = "Module preload did not complete (rc=\(preloadRc)). Guest execution remains blocked."
                return false
            }

            // Stage A: run pre-call validation and write a durable record before
            // touching the guest function.
            var result = KingProbeResult()
            dm_king_probe_precall(1, &result)

            let probeURL = documents.appendingPathComponent("king-probe.txt")
            guard dm_king_probe_write_report(&result, probeURL.path, 0) == 1 else {
                indexMessage = "Stage A could not be written and synced. The guest function was not called. Guest execution remains blocked."
                return false
            }

            // Execute the mapped guest function only if all pre-call checks passed.
            dm_king_probe_execute(&result)
            dm_king_probe_finalize(&result)

            // Stage B: append post-call result and synchronise to disk.
            guard dm_king_probe_write_report(&result, probeURL.path, 1) == 1 else {
                indexMessage = "Stage B could not be written and synced. Guest execution remains blocked."
                return false
            }

            // Gate normal guest execution: only unblock when the probe passed
            // AND the continuation marker exists.
            let continueURL = documents.appendingPathComponent("king-probe-continue")
            let continueMarker = FileManager.default.fileExists(atPath: continueURL.path)
            if result.overall == 1 && continueMarker {
                guard validate(game: manifest, includeGameData: true) else { return false }
                guard dm_ios_prepare_game() != 0 else {
                    indexMessage = "Game files are required for normal guest execution. Guest execution remains blocked."
                    return false
                }
                king_diagnostic_set_complete(1)
                // Launch the guest on a detached thread (front_ios_boot() may have
                // already returned early due to the boot gate).
                dm_ios_launch_guest()
                indexMessage = nil
            } else {
                // Keep the boot gate blocked; normal guest execution cannot proceed.
                if result.overall != 1 {
                    indexMessage = "King execution probe failed (overall=0). Guest execution blocked. See Documents/king-probe.txt."
                } else {
                    indexMessage = "King execution probe passed but continuation marker is absent. Guest execution blocked."
                }
                return false
            }
        }

        booted = dm_ios_main() != 0
        return booted
    }

    static var gameFilesMessage: String? {
        if let indexMessage { return indexMessage }
        guard booted == false, let text = front_ios_boot_message() else { return nil }
        return String(cString: text)
    }
}
