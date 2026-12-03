import SwiftUI
import UIKit

struct BuildsView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        NavigationStack {
            Group {
                if model.builds.isEmpty {
                    emptyState
                } else {
                    List {
                        ForEach(model.builds) { build in
                            NavigationLink {
                                BuildDetailView(buildID: build.id)
                            } label: {
                                VStack(alignment: .leading, spacing: 6) {
                                    HStack {
                                        Text(build.gameName).font(.headline).lineLimit(1)
                                        Spacer()
                                        StatusPill(text: build.status.label, tint: build.status.tint)
                                    }
                                    Text("\(build.finishedStageCount)/\(build.stages.count) stages · \(build.startedAt.formatted(date: .abbreviated, time: .shortened))")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    if build.status == .running {
                                        ProgressView(value: build.progress)
                                    }
                                }
                                .padding(.vertical, 2)
                            }
                        }
                        .onDelete { offsets in
                            for index in offsets { model.deleteBuild(model.builds[index]) }
                        }
                    }
                }
            }
            .navigationTitle("Builds")
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "clock.arrow.circlepath")
                .font(.system(size: 44))
                .foregroundStyle(.secondary)
            Text("No builds yet")
                .font(.title3.weight(.semibold))
            Text("Builds you start appear here, with each stage's outcome and a log you can export.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct BuildDetailView: View {
    @EnvironmentObject private var model: AppModel
    let buildID: UUID

    private var build: BuildJob? {
        model.builds.first { $0.id == buildID }
    }

    var body: some View {
        Group {
            if let build {
                content(for: build)
            } else {
                Text("This build is no longer in the history.")
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Build")
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder
    private func content(for build: BuildJob) -> some View {
        List {
            Section {
                HStack {
                    StatusPill(text: build.status.label, tint: build.status.tint)
                    Spacer()
                    Text(build.startedAt.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if build.status == .running {
                    ProgressView(value: build.progress) {
                        Text("\(build.finishedStageCount) of \(build.stages.count) stages")
                            .font(.caption)
                    }
                }
                if let failure = build.conversionFailure {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("Conversion failed", systemImage: "exclamationmark.octagon.fill")
                            .font(.headline)
                        Text(failure)
                            .font(.footnote)
                            .textSelection(.enabled)
                    }
                    .foregroundStyle(.red)
                    .padding(.vertical, 6)
                } else if let blocker = build.blocker {
                    Text(blocker)
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
            }

            Section("Stages") {
                ForEach(build.stages) { stage in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Image(systemName: stage.state.symbol)
                                .foregroundStyle(stage.state.tint)
                            Text(stage.title).font(.subheadline.weight(.medium))
                            Spacer()
                            if stage.state == .running {
                                ProgressView().controlSize(.mini)
                            }
                        }
                        if let note = stage.note {
                            Text(note)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }

            if let output = build.outputPath {
                Section {
                    ShareLink(
                        item: URL(fileURLWithPath: output),
                        preview: SharePreview((output as NSString).lastPathComponent)
                    ) {
                        Label((output as NSString).lastPathComponent, systemImage: "shippingbox")
                    }
                    Button {
                        UIPasteboard.general.string = output
                    } label: {
                        Label("Copy the path", systemImage: "doc.on.doc")
                    }
                } header: {
                    Text("Output")
                } footer: {
                    Text(build.conversionFailure == nil
                         ? "An IPA existing is not proof of embedded game code. After signing and installation, check the Library's installed-code indicator. Game data is separate."
                         : "This output is not a successful game conversion. Do not treat a base-app fallback as a King-bearing build.")
                }
            }

            Section {
                NavigationLink {
                    DiagnosticsView(buildID: build.id)
                } label: {
                    Label("Full diagnostics", systemImage: "doc.text.magnifyingglass")
                }
                ShareLink(item: model.logText(for: build), preview: SharePreview("SwitchForge log")) {
                    Label("Share the log", systemImage: "square.and.arrow.up")
                }
                Button {
                    UIPasteboard.general.string = model.logText(for: build)
                } label: {
                    Label("Copy the log", systemImage: "doc.on.doc")
                }
                if build.status == .running {
                    Button(role: .destructive) {
                        model.cancelBuild()
                    } label: {
                        Label("Cancel build", systemImage: "stop.circle")
                    }
                }
            }
        }
    }
}
