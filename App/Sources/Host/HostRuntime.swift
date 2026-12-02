import SwiftUI
import UIKit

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

    static var gameFilesMessage: String? {
        if let indexMessage { return indexMessage }
        guard booted == false, let text = front_ios_boot_message() else { return nil }
        return String(cString: text)
    }
}
