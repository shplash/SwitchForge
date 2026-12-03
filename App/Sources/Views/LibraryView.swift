import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct LibraryView: View {
    @EnvironmentObject private var model: AppModel
    @State private var showImporter = false
    @State private var renaming: GameRecord?
    @State private var newName = ""
    @State private var pendingDelete: GameRecord?
    @State private var showKingProbe = false
    @State private var continueFromProbe = false
    @State private var playing = false

    var body: some View {
        NavigationStack {
            Group {
                if model.games.isEmpty {
                    emptyState
                } else {
                    List {
                        ForEach(model.games) { game in
                            NavigationLink(value: game) {
                                row(for: game)
                            }
                        }
                        .onDelete { offsets in
                            if let index = offsets.first { pendingDelete = model.games[index] }
                        }
                    }
                }
            }
            .navigationTitle("Library")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Run King probe") { showKingProbe = true }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        showImporter = true
                    } label: {
                        Label("Import game", systemImage: "plus")
                    }
                }
            }
            .sheet(isPresented: $showKingProbe, onDismiss: {
                if continueFromProbe {
                    continueFromProbe = false
                    playing = true
                }
            }) {
                NavigationStack {
                    KingProbeControlsView(manifest: model.installedGame) {
                        continueFromProbe = true
                        showKingProbe = false
                    }
                }
            }
            .fullScreenCover(isPresented: $playing) {
                HostRuntimeView().ignoresSafeArea()
            }
            .navigationDestination(for: GameRecord.self) { game in
                GameDetailView(game: game)
            }
            .fileImporter(
                isPresented: $showImporter,
                allowedContentTypes: [.item, .folder],
                allowsMultipleSelection: true
            ) { result in
                switch result {
                case .success(let urls):
                    Task { await model.importGame(from: urls) }
                case .failure(let error):
                    model.lastError = error.localizedDescription
                }
            }
            .confirmationDialog(
                "Delete \(pendingDelete?.name ?? "this game") and its files?",
                isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
                titleVisibility: .visible
            ) {
                Button("Delete", role: .destructive) {
                    if let game = pendingDelete { model.deleteGame(game) }
                    pendingDelete = nil
                }
                Button("Cancel", role: .cancel) { pendingDelete = nil }
            } message: {
                Text("The imported game files are removed from this app. Nothing on the original storage is touched.")
            }
            .alert("Rename game", isPresented: Binding(
                get: { renaming != nil }, set: { if !$0 { renaming = nil } }
            )) {
                TextField("Name", text: $newName)
                Button("Save") {
                    if let game = renaming { model.renameGame(game, to: newName) }
                    renaming = nil
                }
                Button("Cancel", role: .cancel) { renaming = nil }
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "square.stack.3d.up")
                .font(.system(size: 44))
                .foregroundStyle(.secondary)
            Text("No games yet")
                .font(.title3.weight(.semibold))
            Text("Import your own legally obtained dump — the base game, and its update and DLC if you have them. Nothing is uploaded anywhere; the files stay in this app.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Button("Import game files") { showImporter = true }
                .buttonStyle(.borderedProminent)
                .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func row(for game: GameRecord) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(game.name)
                    .font(.headline)
                    .lineLimit(2)
                Spacer(minLength: 0)
                StatusPill(text: game.compatibility.label, tint: game.compatibility.tint)
            }
            HStack(spacing: 10) {
                Label(ByteText.string(game.totalBytes), systemImage: "externaldrive")
                if !game.titleID.isEmpty {
                    Label(game.titleID, systemImage: "number")
                }
                if let built = game.lastBuiltAt {
                    Label("Last build \(built.formatted(date: .abbreviated, time: .shortened))", systemImage: "clock")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            InstalledBuildIndicator(gameID: game.id, manifest: model.installedGame)
        }
        .padding(.vertical, 4)
        .contextMenu {
            Button("Rename") {
                newName = game.name
                renaming = game
            }
            Button("Delete", role: .destructive) { pendingDelete = game }
        }
    }
}

struct GameDetailView: View {
    @EnvironmentObject private var model: AppModel
    let game: GameRecord
    @State private var playing = false
    @State private var preparing = false

    private var current: GameRecord {
        model.games.first { $0.id == game.id } ?? game
    }

    var body: some View {
        List {
            Section("Game") {
                DetailRow(label: "Name", value: current.name)
                DetailRow(label: "Title ID", value: current.titleID.isEmpty ? "not read yet" : current.titleID)
                DetailRow(label: "Total size", value: ByteText.string(current.totalBytes))
                DetailRow(label: "Imported", value: current.importedAt.formatted(date: .abbreviated, time: .shortened))
                if let built = current.lastBuiltAt {
                    DetailRow(label: "Last build", value: built.formatted(date: .abbreviated, time: .shortened))
                }
            }

            Section {
                InstalledBuildIndicator(gameID: current.id, manifest: model.installedGame, showsDetails: true)
            } header: {
                Text("Installed game code")
            } footer: {
                Text("Checks this installation's manifest, module index and runtime section hashes. It does not verify an exported IPA, device execution or gameplay; a completed build is not proof of embedded code.")
            }

            if !current.notes.isEmpty {
                Section("Notes") {
                    ForEach(current.notes, id: \.self) { note in
                        Text(note).font(.footnote)
                    }
                }
            }

            Section("Files") {
                ForEach(current.files) { file in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(file.relativePath).font(.subheadline).lineLimit(2)
                            Spacer(minLength: 8)
                            Text(ByteText.string(file.size)).font(.caption).foregroundStyle(.secondary)
                        }
                        HStack(spacing: 6) {
                            StatusPill(text: file.kind.label, tint: file.kind == .unknown ? .orange : .blue)
                            Text(file.summary).font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }

            Section {
                Button {
                    if let manifest = model.installedGame, manifest.gameID == current.id {
                        preparing = true
                        Task {
                            defer { preparing = false }
                            if await HostRuntime.prepare(game: manifest) {
                                playing = true
                            } else {
                                model.lastError = HostRuntime.gameFilesMessage
                                    ?? "The runtime could not prepare this game build."
                            }
                        }
                    } else {
                        model.lastError = "No installed game build for this game. Build and export an IPA for this game first."
                    }
                } label: {
                    Label(preparing ? "Preparing game…" : "Play", systemImage: "play.fill")
                }
                .disabled(preparing)
            } footer: {
                Text(HostRuntime.gameFilesMessage
                     ?? "Runs the game through the built-in NxNative runtime: its settings screen, its touch gamepad and the game's own picture. The game data is read from this app's Documents folder, never from the installed app.")
            }

            Section {
                NavigationLink("Start a build") {
                    BuildSetupView(game: current)
                }
            } footer: {
                Text("The conversion stages are listed in full on the build screen, with what each one needs. Stages that are not implemented say so instead of reporting success.")
            }

            if let probeURL = kingProbeURL, FileManager.default.fileExists(atPath: probeURL.path) {
                Section {
                    NavigationLink("King probe diagnostic") {
                        KingProbeView(url: probeURL)
                    }
                } footer: {
                    Text("Read the saved Stage A and Stage B records. To start another diagnostic without creating files, use Run King probe in the Library toolbar.")
                }
            }
        }
        .fullScreenCover(isPresented: $playing) {
            HostRuntimeView().ignoresSafeArea()
        }
        .navigationTitle(current.name)
        .navigationBarTitleDisplayMode(.inline)
    }

    private var kingProbeURL: URL? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("king-probe.txt")
    }
}

private struct InstalledBuildIndicator: View {
    let gameID: UUID
    let manifest: InstalledGameManifest?
    var showsDetails = false
    @State private var verification: HostRuntime.InstalledVerification?

    private struct Request: Equatable {
        let gameID: UUID
        let manifest: InstalledGameManifest?
    }

    private var request: Request { Request(gameID: gameID, manifest: manifest) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let verification {
                Label("Installed build: \(verification.status.rawValue)", systemImage: symbol(for: verification.status))
                    .font(.caption)
                    .foregroundStyle(tint(for: verification.status))
                if showsDetails, let message = verification.message, !message.isEmpty {
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            } else {
                ProgressView("Checking installed game code…")
                    .font(.caption)
            }
        }
        .task(id: request) {
            verification = nil
            let result = await HostRuntime.installedVerification(gameID: gameID, manifest: manifest)
            guard !Task.isCancelled, result.gameID == gameID else { return }
            verification = result
        }
    }

    private func symbol(for status: HostRuntime.InstalledStatus) -> String {
        switch status {
        case .verified: return "checkmark.shield"
        case .baseApp: return "shippingbox"
        case .manifestMismatch: return "exclamationmark.triangle"
        }
    }

    private func tint(for status: HostRuntime.InstalledStatus) -> Color {
        switch status {
        case .verified: return .green
        case .baseApp: return .secondary
        case .manifestMismatch: return .orange
        }
    }
}

/// Displays the King probe diagnostic report saved at Documents/king-probe.txt.
struct KingProbeView: View {
    let url: URL
    @State private var text = ""

    var body: some View {
        ScrollView {
            Text(text.isEmpty ? "(no diagnostic data available)" : text)
                .textSelection(.enabled)
                .font(.system(.body, design: .monospaced))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
        }
        .navigationTitle("King probe diagnostic")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                Button("Copy") { UIPasteboard.general.string = text }
                    .disabled(text.isEmpty)
                ShareLink(item: url) { Image(systemName: "square.and.arrow.up") }
                Button("Refresh", action: load)
            }
        }
        .onAppear(perform: load)
    }

    private func load() {
        do {
            text = try String(contentsOf: url, encoding: .utf8)
        } catch {
            text = "Could not read Documents/king-probe.txt: \(error.localizedDescription)"
        }
    }
}
