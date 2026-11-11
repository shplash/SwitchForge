import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var model: AppModel

    @State private var showKeyImporter = false
    @State private var metalReport: MetalCompileReport?
    @State private var metalError: String?
    @State private var testingMetal = false

    private var version: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        return "\(short) (\(build))"
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if let summary = model.keySummary {
                        DetailRow(label: "File", value: summary.fileName)
                        DetailRow(label: "Key names", value: "\(summary.keyCount)")
                        ForEach(summary.notes, id: \.self) { note in
                            Text(note).font(.caption).foregroundStyle(.secondary)
                        }
                        Button("Remove keys", role: .destructive) { model.removeKeys() }
                    } else {
                        Text("No key file imported.")
                            .foregroundStyle(.secondary)
                        Button("Import prod.keys") { showKeyImporter = true }
                    }
                } header: {
                    Text("Encryption keys")
                } footer: {
                    Text("Use your own prod.keys. Only the names of the keys are read and stored; the values stay in the app's own folder and are never uploaded, logged or exported.")
                }

                Section {
                    if let report = metalReport {
                        DetailRow(label: "Device", value: report.deviceName)
                        DetailRow(label: "MSL", value: report.languageVersion)
                        DetailRow(label: "Compiled", value: report.compiled ? "yes" : "no")
                        DetailRow(label: "Time", value: String(format: "%.1f ms", report.durationMilliseconds))
                        DetailRow(label: "Functions", value: "\(report.functionNames.count)")
                        Text(report.pipelineNote).font(.caption).foregroundStyle(.secondary)
                        ForEach(report.functionNames, id: \.self) { name in
                            Text(name).font(.caption.monospaced())
                        }
                    }
                    if let metalError {
                        Text(metalError).font(.caption).foregroundStyle(.red)
                    }
                    Button {
                        runMetalTest()
                    } label: {
                        HStack {
                            Label("Test Metal compilation", systemImage: "cpu")
                            if testingMetal {
                                Spacer()
                                ProgressView().controlSize(.mini)
                            }
                        }
                    }
                    .disabled(testingMetal)
                } header: {
                    Text("Metal")
                } footer: {
                    Text("Compiles a small built-in Metal program on this device and builds a compute pipeline from it. This proves the runtime compiler works here. It does not compile a game's shaders: that needs the shader translation stage, which is not built yet.")
                }

                Section("Build") {
                    Text("Builds run in the foreground only. iOS suspends apps in the background, so a build that is interrupted is reported as stopped rather than resumed automatically.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("About") {
                    DetailRow(label: "Version", value: version)
                    DetailRow(label: "Licence", value: "GPL-3.0")
                    NavigationLink("Technical research") { ResearchView() }
                    Link("Upstream nxnative", destination: URL(string: "https://github.com/seedds/nxnative")!)
                }

                Section {
                    Text("SwitchForge is an unofficial tool for interoperability and preservation research. It is not affiliated with, endorsed by or sponsored by Nintendo or Apple. It contains no games, no game files, no keys and no firmware: you supply your own, dumped from hardware and software you own.")
                        .font(.caption)
                }
            }
            .navigationTitle("Settings")
            .fileImporter(
                isPresented: $showKeyImporter,
                allowedContentTypes: [.data, .text],
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    if let url = urls.first { model.importKeys(from: url) }
                case .failure(let error):
                    model.lastError = error.localizedDescription
                }
            }
        }
    }

    private func runMetalTest() {
        testingMetal = true
        metalError = nil
        Task {
            do {
                let report = try await Task.detached(priority: .userInitiated) {
                    try MetalCompiler.compile(source: MetalCompiler.selfTestSource)
                }.value
                metalReport = report
            } catch {
                metalError = error.localizedDescription
                metalReport = nil
            }
            testingMetal = false
        }
    }
}

struct ResearchView: View {
    var body: some View {
        List {
            Section("What works today") {
                Text("Reading a game's package headers and their contents, checking a prod.keys against that content, decrypting the Program NCA's ExeFS, and compiling Metal source on this device.")
                    .font(.subheadline)
            }
            Section("What does not") {
                Text("RomFS extraction, module rewriting, shader translation, linking the game's code and writing an IPA. Each of those stages reports what it is missing instead of pretending to run.")
                    .font(.subheadline)
            }
            Section {
                Text("The evidence for each blocker, and the design that follows from it, is in the repository's docs/technical-research.md and docs/architecture.md.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Technical research")
        .navigationBarTitleDisplayMode(.inline)
    }
}
