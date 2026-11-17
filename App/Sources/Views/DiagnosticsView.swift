import SwiftUI
import UIKit

/// The detailed log for one build, in full.
///
/// The build screen's log is the summary: one line per step, written for someone
/// watching. This is the other thing — every offset, hash, key *label* and refusal in
/// the order they happened — because when a build stops on a phone there is no
/// debugger and no console, and this text is the only witness.
///
/// It is rendered in a monospaced `Text` inside a `ScrollView` rather than a `List`:
/// a 40,000-line `List` of separate views would be slow on a phone, and one text
/// block scrolls and selects as a whole.
struct DiagnosticsView: View {
    @EnvironmentObject private var model: AppModel
    let buildID: UUID

    @State private var text: String = "Reading the log…"
    @State private var filter: Filter = .everything

    enum Filter: String, CaseIterable, Identifiable {
        case everything = "Everything"
        case problems = "Problems only"

        var id: String { rawValue }
    }

    private var build: BuildJob? { model.builds.first { $0.id == buildID } }

    var body: some View {
        VStack(spacing: 0) {
            Picker("Show", selection: $filter) {
                ForEach(Filter.allCases) { option in
                    Text(option.rawValue).tag(option)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)
            .padding(.vertical, 8)

            Divider()

            ScrollView([.vertical, .horizontal]) {
                Text(displayed)
                    .font(.system(size: 10, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
        }
        .navigationTitle("Diagnostics")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    UIPasteboard.general.string = displayed
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .accessibilityLabel("Copy the log")
                ShareLink(item: displayed, preview: SharePreview("SwitchForge diagnostics")) {
                    Image(systemName: "square.and.arrow.up")
                }
            }
        }
        .task(id: buildID) { await load() }
    }

    /// Applies the filter without touching the file, so switching is instant.
    private var displayed: String {
        switch filter {
        case .everything:
            return text
        case .problems:
            return text
                .split(separator: "\n", omittingEmptySubsequences: false)
                .filter { line in
                    let s = String(line)
                    // Keep the header, which is before the events, and anything that
                    // is not a plain trace or debug line.
                    if !s.hasPrefix("20") { return true }
                    return s.contains(" WARN ") || s.contains(" ERROR")
                }
                .joined(separator: "\n")
        }
    }

    /// Reads the log off the main actor: a 64 MB file must not be read on the
    /// thread that draws the screen.
    private func load() async {
        guard let build else {
            text = "This build is no longer in the history."
            return
        }
        let url = model.diagnosticsURL(for: build.id)
        let recorded = await Task.detached(priority: .userInitiated) {
            try? String(contentsOf: url, encoding: .utf8)
        }.value
        if let recorded {
            text = recorded
        } else {
            // A build that has not written anything yet, or one whose file is gone.
            text = Diagnostics.report(title: build.gameName, header: Diagnostics.environment())
        }
    }
}
