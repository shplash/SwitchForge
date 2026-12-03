import SwiftUI
import UIKit
import CryptoKit

/// The NxNative runtime's own root view: the game picture and the touch gamepad, with the
/// settings screen (Launcher.swift) over it until Play, and the in-game menu on the pad.
struct HostRuntimeView: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> UIViewController { front_ios_root() }
    func updateUIViewController(_ controller: UIViewController, context: Context) {}
}

/// The King probe function offset within subsdk1 (matches the C definition in
/// EmbeddedModules.c).
private static let KING_PROBE_FUNCTION_OFFSET: UInt64 = 0x336c50

/// What has to happen before the runtime's root view appears: `dm_ios_main` is the boot half
/// of upstream's `main.m` (directories, log, environment, module preload), split out of `main`
/// so a SwiftUI app provides the entry point instead of a second `UIApplicationMain`.
///
/// It runs on Play and not at launch: it looks for the game's files, so a link this app has
/// not made yet — a build that finishes after launch — is found by the next Play, and a build
/// that publishes nothing leaves the reason for the player rather than a dead screen.
enum HostRuntime {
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

    /// Prepares the runtime for a specific installed game build.
    ///
    /// Validates the embedded module index, reserved section hashes, gate count,
    /// module names/build IDs, and ROMFS identity before calling `dm_ios_main`.
    /// Returns false with `gameFilesMessage` set on any validation failure.
    ///
    /// When King diagnostic mode is enabled (DM_KING_PROBE=1 in the environment
    /// or Documents/king-probe.enable exists), runs the King execution probe
    /// after all validation passes, writes a crash-resilient diagnostic report
    /// to Documents/king-probe.txt (Stage A before the guest call, Stage B after),
    /// and gates normal guest execution behind the boot gate and the optional
    /// Documents/king-probe-continue marker.
    static func prepare(game manifest: InstalledGameManifest) -> Bool {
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
            let name = withUnsafeBytes(of: &row.name) { buffer in
                buffer.baseAddress?.assumingMemoryBound(to: CChar.self).map { String(cString: $0) } ?? ""
            }
            let buildID = withUnsafeBytes(of: &row.buildID) { buffer in
                buffer.baseAddress?.assumingMemoryBound(to: CChar.self).map { String(cString: $0) } ?? ""
            }
            let expected = manifest.modules[i]
            if name != expected.name {
                indexMessage = "Module \(i) name mismatch: embedded '\(name)', manifest '\(expected.name)'."
                return false
            }
            if buildID != expected.buildID {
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

        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let romfsURL = documents.appendingPathComponent(RomFSIdentity.hostImageName)
        do {
            if !try InstalledGameManifest.imageMatches(romfsURL, expectedIdentity: manifest.romFSIdentity) {
                indexMessage = "The game data image does not match the installed build's RomFS identity."
                return false
            }
        } catch {
            indexMessage = "The game data image could not be verified: \(error.localizedDescription)"
            return false
        }

        indexMessage = nil
        manifestGameID = manifest.gameID.uuidString
        manifestBuildID = manifest.buildID

        // Determine whether King diagnostic mode is opted in.
        // Accepted sources: DM_KING_PROBE=1 in the process environment, or
        // Documents/king-probe.enable marker file (usable on sideloaded iPhone
        // where arbitrary launch environment variables cannot be set).
        let enableURL = documents.appendingPathComponent("king-probe.enable")
        let enableMarker = FileManager.default.fileExists(atPath: enableURL.path)
        let diagnosticEnabled = ProcessInfo.processInfo.environment["DM_KING_PROBE"] == "1" || enableMarker

        if diagnosticEnabled {
            // Block front_ios_boot() from starting dm_main() until the diagnostic
            // completes or is cleared. This prevents UIKit from independently
            // launching the guest while we are probing.
            dm_king_set_diagnostic_block(true)

            // Initialise the host environment (boot_env starts the preload thread
            // in the background). dm_ios_main() is idempotent; calling it here
            // ensures preload is running before we wait for it.
            let bootOk = dm_ios_main() != 0
            if !bootOk {
                dm_king_set_diagnostic_block(false)
                indexMessage = "Host environment initialisation failed."
                return false
            }

            // Wait for module preloading to complete before probing.
            let preloadRc = dm_host_preload_wait()
            if preloadRc != 1 {
                dm_king_set_diagnostic_block(false)
                indexMessage = "Module preload did not complete (rc=\(preloadRc))."
                return false
            }

            // Stage A: run pre-call validation and write a durable record before
            // touching the guest function.
            var result = KingProbeResult()
            dm_king_probe_precall(1, &result)

            let probeURL = documents.appendingPathComponent("king-probe.txt")
            let stageA = probeStageAText(result)
            do {
                try stageA.write(to: probeURL, atomically: true, encoding: .utf8)
                try fsyncFile(at: probeURL)
            } catch {
                dm_king_set_diagnostic_block(false)
                indexMessage = "King probe Stage A log could not be written: \(error.localizedDescription)"
                return false
            }

            // Execute the mapped guest function only if all pre-call checks passed.
            dm_king_probe_execute(&result)
            dm_king_probe_finalize(&result)

            // Stage B: append post-call result and synchronise to disk.
            let stageB = probeStageBText(result)
            do {
                if let handle = try? FileHandle(forWritingTo: probeURL) {
                    handle.seekToEndOfFile()
                    if let data = stageB.data(using: .utf8) {
                        handle.write(data)
                    }
                    try handle.synchronize()
                    handle.close()
                } else {
                    try stageB.write(to: probeURL, atomically: true, encoding: .utf8)
                    try fsyncFile(at: probeURL)
                }
            } catch {
                dm_king_set_diagnostic_block(false)
                indexMessage = "King probe Stage B log could not be written: \(error.localizedDescription)"
                return false
            }

            // Persist the complete diagnostic for on-device inspection.
            do {
                try probeDiagnosticText(result).write(to: probeURL, atomically: true, encoding: .utf8)
                try fsyncFile(at: probeURL)
            } catch {
                dm_king_set_diagnostic_block(false)
                indexMessage = "King probe result could not be written: \(error.localizedDescription)"
                return false
            }

            // Gate normal guest execution: only unblock when the probe passed
            // AND the continuation marker exists.
            let continueURL = documents.appendingPathComponent("king-probe-continue")
            let continueMarker = FileManager.default.fileExists(atPath: continueURL.path)
            if result.overall == 1 && continueMarker {
                dm_king_set_diagnostic_complete(true)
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

    /// Ensures the diagnostic boot gate is set or cleared. Implemented in C
    /// (Host/host/main.c) and declared in front.h via the bridging header.
    private static func dm_king_set_diagnostic_block(_ block: Bool) {
        king_diagnostic_set_block(block ? 1 : 0)
    }

    /// Renders Stage A of the diagnostic report: everything known before calling
    /// the guest function, including the explicit "PROBE STARTED" marker.
    private static func probeStageAText(_ result: KingProbeResult) -> String {
        var lines: [String] = []
        lines.append("King Execution Probe — Stage A (pre-call)")
        lines.append("==============================================")
        lines.append("Timestamp: \(cString32(result.timestamp))")
        lines.append("Diagnostic opt-in source: \(ProcessInfo.processInfo.environment["DM_KING_PROBE"] == "1" ? "environment variable DM_KING_PROBE=1" : "Documents/king-probe.enable marker file")")
        lines.append("App version: \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] ?? "unknown"), build: \(Bundle.main.infoDictionary?["CFBundleVersion"] ?? "unknown")")
        lines.append("Game ID: \(manifestGameID)")
        lines.append("Manifest build ID: \(manifestBuildID)")
        lines.append("Device architecture: \(ProcessInfo.processInfo.operatingSystemVersionString)")
        lines.append("")
        lines.append("Pre-call validation results:")
        lines.append("  1. Signed module index active: \(result.check_index_active == 1 ? "PASS" : "FAIL")")
        lines.append("  2. Module subsdk1 loaded: \(result.check_module_loaded == 1 ? "PASS" : "FAIL")")
        lines.append("  3. Module build ID matches: \(result.check_build_id == 1 ? "PASS" : "FAIL")")
        lines.append("  4. Code section size matches: \(result.check_section_size == 1 ? "PASS" : "FAIL")")
        lines.append("  5. Memory protections correct: \(result.check_memory_protections == 1 ? "PASS" : "FAIL")")
        lines.append("  6. Instruction bytes match: \(result.check_instruction_bytes == 1 ? "PASS" : "FAIL")")
        lines.append("  7. Not traced by debugger: \(result.check_not_traced == 1 ? "PASS" : "FAIL")")
        lines.append("")
        lines.append("Pre-call details:")
        lines.append("  Module name: \(cString16(result.module_name))")
        lines.append("  Module build ID: \(cString33(result.module_build_id))")
        lines.append("  Expected build ID: \(cString33(result.expected_build_id))")
        lines.append("  Preload completed: \(result.preload_completed == 1 ? "YES" : "NO")")
        lines.append("  Index active: \(result.index_active == 1 ? "YES" : "NO")")
        lines.append("  Expected code section size: \(result.expected_section_size)")
        lines.append("  Actual code section size: \(result.actual_section_size)")
        lines.append("  Expected instruction 0: 0x\(String(result.expected_insn0, radix: 16))")
        lines.append("  Actual instruction 0: 0x\(String(result.actual_insn0, radix: 16))")
        lines.append("  Expected instruction 1: 0x\(String(result.expected_insn1, radix: 16))")
        lines.append("  Actual instruction 1: 0x\(String(result.actual_insn1, radix: 16))")
        lines.append("  Text protections: current=0x\(String(result.text_prot_current, radix: 16)) maximum=0x\(String(result.text_prot_maximum, radix: 16))")
        lines.append("  Data protections: current=0x\(String(result.data_prot_current, radix: 16)) maximum=0x\(String(result.data_prot_maximum, radix: 16))")
        lines.append("  Key protections: current=0x\(String(result.key_prot_current, radix: 16)) maximum=0x\(String(result.key_prot_maximum, radix: 16))")
        lines.append("  Function address about to be invoked: module base + 0x\(String(KING_PROBE_FUNCTION_OFFSET, radix: 16))")
        lines.append("")
        lines.append("PROBE STARTED — ABOUT TO CALL FUNCTION AT module base + 0x\(String(KING_PROBE_FUNCTION_OFFSET, radix: 16))")
        lines.append("")
        return lines.joined(separator: "\n") + "\n"
    }

    /// Renders Stage B of the diagnostic report: everything known after calling
    /// the guest function.
    private static func probeStageBText(_ result: KingProbeResult) -> String {
        var lines: [String] = []
        lines.append("King Execution Probe — Stage B (post-call)")
        lines.append("==============================================")
        lines.append("Function return value: \(result.function_return_value)")
        lines.append("Expected return value: \(result.expected_return_value)")
        lines.append("Guest function executed: \(result.check_function_executed == 1 ? "YES" : "NO")")
        lines.append("Overall result: \(result.overall == 1 ? "PASS" : "FAIL")")
        lines.append("")
        return lines.joined(separator: "\n") + "\n"
    }

    /// Synchronises a file to disk using POSIX fsync.
    private static func fsyncFile(at url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        try handle.synchronize()
        handle.close()
    }

    /// The game ID from the current manifest (set during validation).
    private static var manifestGameID: String = ""
    /// The manifest build ID (set during validation).
    private static var manifestBuildID: String = ""

    /// Renders a KingProbeResult as a human-readable structured diagnostic report.
    private static func probeDiagnosticText(_ result: KingProbeResult) -> String {
        var lines: [String] = []
        lines.append("King Execution Probe Diagnostic Report")
        lines.append("=====================================")
        lines.append("Timestamp: \(cString32(result.timestamp))")
        lines.append("Diagnostic mode enabled: \(result.diagnostic_enabled == 1 ? "YES" : "NO")")
        lines.append("")
        lines.append("Individual checks:")
        lines.append("  1. Signed module index active: \(result.check_index_active == 1 ? "PASS" : "FAIL")")
        lines.append("  2. Module subsdk1 loaded: \(result.check_module_loaded == 1 ? "PASS" : "FAIL")")
        lines.append("  3. Module build ID matches: \(result.check_build_id == 1 ? "PASS" : "FAIL")")
        lines.append("  4. Code section size matches: \(result.check_section_size == 1 ? "PASS" : "FAIL")")
        lines.append("  5. Memory protections correct: \(result.check_memory_protections == 1 ? "PASS" : "FAIL")")
        lines.append("  6. Instruction bytes match: \(result.check_instruction_bytes == 1 ? "PASS" : "FAIL")")
        lines.append("  7. Not traced by debugger: \(result.check_not_traced == 1 ? "PASS" : "FAIL")")
        lines.append("  8. Guest function executed: \(result.check_function_executed == 1 ? "PASS" : "FAIL")")
        lines.append("")
        lines.append("Details:")
        lines.append("  Module name: \(cString16(result.module_name))")
        lines.append("  Module build ID: \(cString33(result.module_build_id))")
        lines.append("  Expected build ID: \(cString33(result.expected_build_id))")
        lines.append("  Preload completed: \(result.preload_completed == 1 ? "YES" : "NO")")
        lines.append("  Index active: \(result.index_active == 1 ? "YES" : "NO")")
        lines.append("  Expected code section size: \(result.expected_section_size)")
        lines.append("  Actual code section size: \(result.actual_section_size)")
        lines.append("  Expected instruction 0: 0x\(String(result.expected_insn0, radix: 16))")
        lines.append("  Actual instruction 0: 0x\(String(result.actual_insn0, radix: 16))")
        lines.append("  Expected instruction 1: 0x\(String(result.expected_insn1, radix: 16))")
        lines.append("  Actual instruction 1: 0x\(String(result.actual_insn1, radix: 16))")
        lines.append("  Text protections: current=0x\(String(result.text_prot_current, radix: 16)) maximum=0x\(String(result.text_prot_maximum, radix: 16))")
        lines.append("  Data protections: current=0x\(String(result.data_prot_current, radix: 16)) maximum=0x\(String(result.data_prot_maximum, radix: 16))")
        lines.append("  Key protections: current=0x\(String(result.key_prot_current, radix: 16)) maximum=0x\(String(result.key_prot_maximum, radix: 16))")
        lines.append("  Function return value: \(result.function_return_value)")
        lines.append("  Expected return value: \(result.expected_return_value)")
        lines.append("")
        lines.append("Overall: \(result.overall == 1 ? "PASS" : "FAIL")")
        return lines.joined(separator: "\n") + "\n"
    }

    /// Converts a fixed-size C char array from a bridged struct to a Swift String.
    private static func cString16(_ bytes: (Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8)) -> String {
        var cChars: [CChar] = []
        withUnsafePointer(to: bytes) { ptr in
            let bytePtr = UnsafeRawBufferPointer(start: ptr, count: MemoryLayout.size(ofValue: bytes))
            for b in bytePtr {
                if b == 0 { break }
                cChars.append(CChar(b))
            }
        }
        return String(cString: cChars)
    }
    private static func cString32(_ bytes: (Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8)) -> String {
        var cChars: [CChar] = []
        withUnsafePointer(to: bytes) { ptr in
            let bytePtr = UnsafeRawBufferPointer(start: ptr, count: MemoryLayout.size(ofValue: bytes))
            for b in bytePtr {
                if b == 0 { break }
                cChars.append(CChar(b))
            }
        }
        return String(cString: cChars)
    }
    private static func cString33(_ bytes: (Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8)) -> String {
        var cChars: [CChar] = []
        withUnsafePointer(to: bytes) { ptr in
            let bytePtr = UnsafeRawBufferPointer(start: ptr, count: MemoryLayout.size(ofValue: bytes))
            for b in bytePtr {
                if b == 0 { break }
                cChars.append(CChar(b))
            }
        }
        return String(cString: cChars)
    }

    static var gameFilesMessage: String? {
        if let indexMessage { return indexMessage }
        guard booted == false, let text = front_ios_boot_message() else { return nil }
        return String(cString: text)
    }
}
