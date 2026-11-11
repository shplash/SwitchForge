import SwiftUI

struct NewBuildView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if model.games.isEmpty {
                        Text("Import a game first, in the Library tab.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(model.games) { game in
                            NavigationLink {
                                BuildSetupView(game: game)
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(game.name).font(.headline)
                                    Text("\(ByteText.string(game.totalBytes)) · \(game.files.count) file\(game.files.count == 1 ? "" : "s")")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                } header: {
                    Text("Choose a game")
                } footer: {
                    Text("A build runs on this device only. Nothing is sent to a server, and no game file or key ever leaves the app.")
                }

                Section("Before you start") {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Your own game files")
                            Text("A base game, and its update and DLC if you have them. This app never supplies them.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } icon: { Image(systemName: "externaldrive.badge.checkmark") }

                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Your own prod.keys")
                            Text(model.keySummary == nil ? "Not imported yet — import it in Settings." : "Imported.")
                                .font(.caption)
                                .foregroundStyle(model.keySummary == nil ? .orange : .secondary)
                        }
                    } icon: { Image(systemName: "key") }

                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Free space")
                            Text("About twice the game's size plus 10 GB. A build writes extracted data, a shader library and a packed output.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } icon: { Image(systemName: "internaldrive") }
                }
            }
            .navigationTitle("New Build")
        }
    }
}

struct BuildSetupView: View {
    @EnvironmentObject private var model: AppModel
    let game: GameRecord

    @State private var kind: PipelineKind = .conversion

    private var stages: [BuildStage] { StageCatalog.stages(for: kind) }

    var body: some View {
        List {
            Section("Game") {
                DetailRow(label: "Name", value: game.name)
                DetailRow(label: "Size", value: ByteText.string(game.totalBytes))
                DetailRow(label: "Files", value: "\(game.files.count)")
                DetailRow(label: "Keys", value: model.keySummary == nil ? "not imported" : "imported")
            }

            Section("What to build") {
                Picker("Pipeline", selection: $kind) {
                    Text("Full conversion").tag(PipelineKind.conversion)
                    Text("Shaders only").tag(PipelineKind.shaderLab)
                }
                .pickerStyle(.segmented)

                Text(kind == .conversion
                     ? "Every stage of the conversion, from reading the dump to writing an IPA."
                     : "The shader stages only. This is the prototype path: it stops at the stages that are not implemented, like the full conversion does.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Stages") {
                ForEach(stages) { stage in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(stage.title).font(.subheadline.weight(.medium))
                        Text(stage.detail).font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                }
            }

            Section {
                Button {
                    model.startBuild(for: game, kind: kind)
                } label: {
                    Label("Start build", systemImage: "hammer.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.isBuilding)
            } footer: {
                Text(model.isBuilding
                     ? "A build is already running. Wait for it to finish or cancel it first."
                     : "Builds run only while the app is open. iOS suspends apps in the background, so a long build has to be restarted if you leave it.")
            }
        }
        .navigationTitle("Build \(game.name)")
        .navigationBarTitleDisplayMode(.inline)
    }
}
