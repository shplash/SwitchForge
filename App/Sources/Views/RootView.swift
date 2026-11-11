import SwiftUI

struct RootView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        TabView {
            LibraryView()
                .tabItem { Label("Library", systemImage: "square.stack.3d.up") }

            NewBuildView()
                .tabItem { Label("New Build", systemImage: "hammer") }

            BuildsView()
                .tabItem { Label("Builds", systemImage: "clock.arrow.circlepath") }

            StorageView()
                .tabItem { Label("Storage", systemImage: "internaldrive") }

            SettingsView()
                .tabItem { Label("Settings", systemImage: "gearshape") }
        }
        .alert("Something went wrong", isPresented: Binding(
            get: { model.lastError != nil },
            set: { if !$0 { model.lastError = nil } }
        )) {
            Button("OK", role: .cancel) { model.lastError = nil }
        } message: {
            Text(model.lastError ?? "")
        }
    }
}

/// A small labelled row used across the app.
struct DetailRow: View {
    var label: String
    var value: String

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
                .foregroundStyle(.secondary)
            Spacer(minLength: 12)
            Text(value)
                .multilineTextAlignment(.trailing)
        }
        .font(.subheadline)
    }
}

struct StatusPill: View {
    var text: String
    var tint: Color

    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(tint.opacity(0.16), in: Capsule())
            .foregroundStyle(tint)
    }
}

extension Compatibility {
    var tint: Color {
        switch self {
        case .registered: return .green
        case .provisional: return .orange
        case .unknown: return .secondary
        }
    }

    var label: String {
        switch self {
        case .registered: return "Known game"
        case .provisional: return "Provisional"
        case .unknown: return "Unrecognised"
        }
    }
}

extension StageState {
    var tint: Color {
        switch self {
        case .pending: return .secondary
        case .running: return .blue
        case .done: return .green
        case .skipped: return .secondary
        case .blocked: return .orange
        case .failed: return .red
        }
    }

    var symbol: String {
        switch self {
        case .pending: return "circle"
        case .running: return "circle.dotted"
        case .done: return "checkmark.circle.fill"
        case .skipped: return "minus.circle"
        case .blocked: return "exclamationmark.octagon"
        case .failed: return "xmark.circle.fill"
        }
    }
}

extension BuildStatus {
    var tint: Color {
        switch self {
        case .running: return .blue
        case .finished: return .green
        case .blocked: return .orange
        case .failed: return .red
        case .cancelled: return .secondary
        }
    }
}
