import SwiftUI
import UIKit

/// The NxNative runtime's own root view: the game picture and the touch gamepad, with the
/// settings screen (Launcher.swift) over it until Play, and the in-game menu on the pad.
struct HostRuntimeView: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> UIViewController { front_ios_root() }
    func updateUIViewController(_ controller: UIViewController, context: Context) {}
}

/// What the app has to do before the runtime's root view appears: `dm_ios_main` is the boot
/// half of upstream's `main.m` (directories, log, environment, module preload), split out of
/// `main` so a SwiftUI app provides the entry point instead of a second `UIApplicationMain`.
enum HostRuntime {
    private static var booted = false

    @discardableResult
    static func boot() -> Bool {
        if booted { return front_ios_boot_ok() != 0 }
        booted = true
        return dm_ios_main() != 0
    }

    static var gameFilesMessage: String? {
        guard let text = front_ios_boot_message() else { return nil }
        return String(cString: text)
    }

    static var deviceMessage: String? {
        guard let text = front_ios_device_check() else { return nil }
        return String(cString: text)
    }
}
