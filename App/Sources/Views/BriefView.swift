import SwiftUI
import UIKit

/// The full handover brief the project is worked from, as it ships inside the app.
///
/// It is a resource, not a web page: a build of this app has to be able to explain itself
/// with nothing else installed, which is the same reason the notices and the licence ride
/// along. The text is selectable and can be copied or shared whole, because its whole
/// purpose is to be handed to somebody else.
struct BriefView: View {
    @State private var text = ""

    var body: some View {
        ScrollView([.vertical, .horizontal]) {
            Text(text.isEmpty ? "The brief is missing from this build." : text)
                .font(.system(size: 11, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
        }
        .navigationTitle("Handover brief")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    UIPasteboard.general.string = text
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .accessibilityLabel("Copy the brief")
                ShareLink(item: text, preview: SharePreview("SwitchForge brief")) {
                    Image(systemName: "square.and.arrow.up")
                }
            }
        }
        .task { await load() }
    }

    private func load() async {
        guard text.isEmpty else { return }
        let url = Bundle.main.url(forResource: "SwitchForge-Brief", withExtension: "md")
        let loaded = await Task.detached(priority: .userInitiated) {
            url.flatMap { try? String(contentsOf: $0, encoding: .utf8) }
        }.value
        text = loaded ?? ""
    }
}
