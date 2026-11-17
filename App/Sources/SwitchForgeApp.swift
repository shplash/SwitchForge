import SwiftUI

@main
struct SwitchForgeApp: App {
    @StateObject private var model = AppModel()

    init() { HostRuntime.boot() }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(model)
                .task { await model.load() }
        }
    }
}
