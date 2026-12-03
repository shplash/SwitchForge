import SwiftUI
import UIKit

struct KingProbeControlsView: View {
    let manifest: InstalledGameManifest?
    let onContinue: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var isRunning = false
    @State private var phase = KingProbeSession.Phase.idle
    @State private var sessionID: UUID?
    @State private var message = ""
    @State private var reportRevision = 0
    @State private var reportText = ""
    @State private var confirmGame = false

    private var supportsProbe: Bool {
        manifest?.modules.contains {
            $0.name == "subsdk1" && $0.buildID.lowercased() == "ab62fe8edd07a6a293f885d54359e559"
        } == true
    }

    var body: some View {
        List {
            Section("King execution diagnostic") {
                Text("No game data or prod.keys is needed for this probe. This app must already carry the expected indexed King modules and manifest.")
                if !supportsProbe {
                    Text("This is not the expected King-bearing build. A base converter IPA cannot run the probe.")
                        .foregroundStyle(.orange)
                }
                Button("Run King probe", action: begin)
                    .disabled(isRunning || !supportsProbe || phase == .continued)
                Text("Creates the opt-in marker, preloads the modules and saves Stage A. It does not call guest code.")
                    .font(.footnote).foregroundStyle(.secondary)
            }

            Section("Explicit continuation") {
                Button("Continue probe", action: continueProbe)
                    .disabled(isRunning || phase != .ready)
                Text("Calls only the checked King function at subsdk1 + 0x336c50, then saves Stage B. It does not start dm_main or the game.")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("Continue to game") { confirmGame = true }
                    .disabled(isRunning || phase != .passed)
                Text("Requires a passing probe and a matching Documents/romfs.img. A marker file alone never authorizes game startup.")
                    .font(.footnote).foregroundStyle(.secondary)
            }

            if isRunning || !message.isEmpty {
                Section("Status") {
                    if isRunning { ProgressView("Preparing diagnostic…") }
                    if !message.isEmpty { Text(message).textSelection(.enabled) }
                }
            }

            Section("Saved diagnostic — all runs") {
                if !reportText.isEmpty {
                    Text(reportText)
                        .font(.system(.footnote, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("Copy all probe runs") { UIPasteboard.general.string = reportText }
                    ShareLink(item: HostRuntime.kingProbeURL) {
                        Label("Share king-probe.txt", systemImage: "square.and.arrow.up")
                    }
                } else {
                    Text("No saved report yet. Stage A appears here before any guest call.")
                        .foregroundStyle(.secondary)
                }
                NavigationLink("Read Stage A and Stage B") {
                    KingProbeView(url: HostRuntime.kingProbeURL).id(reportRevision)
                }
                Text("Documents/king-probe.txt")
                    .font(.footnote.monospaced())
            }
        }
        .navigationTitle("King probe")
        .navigationBarTitleDisplayMode(.inline)
        .interactiveDismissDisabled(isRunning)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Close") { dismiss() }.disabled(isRunning)
            }
        }
        .onAppear {
            sessionID = HostRuntime.kingProbeSnapshot.sessionID
            refresh()
        }
        .confirmationDialog("Start normal guest execution?", isPresented: $confirmGame, titleVisibility: .visible) {
            Button("Continue to game", action: continueGame)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The probe alone does not establish that King can boot or render. Full game-data validation runs before releasing the diagnostic gate.")
        }
    }

    private func begin() {
        guard !isRunning, let manifest else { return }
        let id = UUID()
        sessionID = id
        confirmGame = false
        isRunning = true
        message = "Preloading indexed modules without game data. Normal guest execution is blocked."
        Task { @MainActor in
            _ = await HostRuntime.beginKingProbe(game: manifest, sessionID: id)
            refresh()
        }
    }

    private func continueProbe() {
        guard !isRunning, let sessionID else { return }
        isRunning = true
        message = "Calling the checked probe function. The durable Stage A record is already saved."
        Task { @MainActor in
            _ = await HostRuntime.continueKingProbe(sessionID: sessionID)
            refresh()
        }
    }

    private func continueGame() {
        guard !isRunning, let sessionID else { return }
        isRunning = true
        message = "Validating the full installed game and data image."
        Task { @MainActor in
            let continued = await HostRuntime.continueAfterKingProbe(sessionID: sessionID)
            refresh()
            if continued { onContinue() }
        }
    }

    private func refresh() {
        let snapshot = HostRuntime.kingProbeSnapshot
        if sessionID == snapshot.sessionID {
            phase = snapshot.phase
            message = snapshot.message ?? (snapshot.busy ? "Startup preparation is still running." : "No diagnostic status was reported.")
        } else {
            phase = .idle
            message = "This diagnostic session was replaced or could not start. Run a new probe before continuing."
        }
        reportRevision += 1
        loadReport()
        isRunning = false
    }

    private func loadReport() {
        guard FileManager.default.fileExists(atPath: HostRuntime.kingProbeURL.path) else {
            reportText = ""
            return
        }
        do {
            reportText = try String(contentsOf: HostRuntime.kingProbeURL, encoding: .utf8)
        } catch {
            reportText = "Could not read Documents/king-probe.txt: \(error.localizedDescription)"
        }
    }
}
