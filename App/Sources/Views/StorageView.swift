import SwiftUI

struct StorageView: View {
    @EnvironmentObject private var model: AppModel
    @State private var entries: [StorageEntry] = []
    @State private var loading = true
    @State private var confirmingClearBuilds = false

    var body: some View {
        NavigationStack {
            List {
                Section("Used by SwitchForge") {
                    if loading {
                        ProgressView()
                    } else {
                        ForEach(entries.filter { $0.name != "Free on device" }) { entry in
                            HStack {
                                Text(entry.name)
                                Spacer()
                                Text(ByteText.string(entry.bytes))
                                    .font(.callout.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                if let free = entries.first(where: { $0.name == "Free on device" }) {
                    Section("Device") {
                        HStack {
                            Text("Free space")
                            Spacer()
                            Text(ByteText.string(free.bytes))
                                .font(.callout.monospacedDigit())
                                .foregroundStyle(free.bytes < 15_000_000_000 ? .orange : .secondary)
                        }
                        if free.bytes < 15_000_000_000 {
                            Text("A build needs about twice the game's size plus 10 GB. This device may not have room for a large game.")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    }
                }

                Section {
                    Button("Clear build history") { confirmingClearBuilds = true }
                    Button("Clear cache") {
                        model.clearCache()
                        Task { await refresh() }
                    }
                } footer: {
                    Text("Clearing build history removes the records and logs, not your imported games or keys.")
                }
            }
            .navigationTitle("Storage")
            .task { await refresh() }
            .refreshable { await refresh() }
            .confirmationDialog("Clear the build history?", isPresented: $confirmingClearBuilds, titleVisibility: .visible) {
                Button("Clear", role: .destructive) {
                    model.clearBuilds()
                    Task { await refresh() }
                }
                Button("Cancel", role: .cancel) {}
            }
        }
    }

    private func refresh() async {
        loading = true
        entries = await model.storageReport()
        loading = false
    }
}
