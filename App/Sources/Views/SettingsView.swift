import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var model: AppModel

    @State private var showKeyImporter = false
    @State private var metalReport: MetalCompileReport?
    @State private var metalError: String?
    @State private var testingMetal = false
    @State private var machOReport: MachOSelfTest.Report?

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

                Section {
                    if let report = machOReport {
                        if let type = report.fileType {
                            DetailRow(label: "Executable is", value: MachO.fileTypeName(type))
                        }
                        DetailRow(label: "Section in file", value: report.sectionInFile ? "yes" : "no")
                        DetailRow(label: "Section in memory", value: report.sectionInMemory ? "yes" : "no")
                        DetailRow(label: "Marker matches", value: report.markerMatches ? "yes" : "no")
                        if let size = report.declaredSize {
                            DetailRow(label: "Section size", value: "\(size) bytes")
                        }
                        if let address = report.memoryAddress {
                            DetailRow(
                                label: "Address",
                                value: "0x" + String(address, radix: 16)
                            )
                        }
                        if let bytes = report.memoryBytes {
                            DetailRow(
                                label: "Read back",
                                value: bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
                            )
                        }
                        Text(report.note).font(.caption).foregroundStyle(.secondary)
                    }
                    Button {
                        machOReport = MachOSelfTest.run()
                    } label: {
                        Label("Check the executable's sections", systemImage: "doc.badge.gearshape")
                    }
                } header: {
                    Text("Executable")
                } footer: {
                    Text("Reads this app's own executable and asks the system for a section the Mach-O generator would add. The ordinary build has no such section; the separate machotest build does, and only that build can report the marker coming back.")
                }

                Section("Build") {
                    Text("Builds run in the foreground only. iOS suspends apps in the background, so a build that is interrupted is reported as stopped rather than resumed automatically.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("About") {
                    DetailRow(label: "Version", value: version)
                    DetailRow(label: "Licence", value: "MIT")
                    NavigationLink("Technical research") { ResearchView() }
                    NavigationLink("Handover brief") { BriefView() }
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
                Text("Reading a game's package headers and their contents, checking a prod.keys against that content, decrypting the Program NCA, extracting its ExeFS, extracting the base game's RomFS with its IVFC chain verified, writing the game data as one verified image, and compiling Metal source on this device.")
                    .font(.subheadline)
            }
            Section("What does not") {
                Text("Merging a game update's RomFS, module rewriting, shader translation, and the game's executable. The Mach-O half of the executable design is built and tested, but no game's code has been appended to a real executable yet. Each stage reports what it is missing instead of pretending to run.")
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
