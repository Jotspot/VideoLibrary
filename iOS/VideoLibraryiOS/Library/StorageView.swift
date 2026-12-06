import SwiftUI

/// Library › Free Up Space: what the videos take, and quick ways to clear
/// watched videos, old ones or whole channels.
struct StorageView: View {
    @Environment(PhoneLibraryStore.self) private var store
    @Environment(PhoneSyncService.self) private var sync
    @Environment(\.dismiss) private var dismiss
    @State private var pendingDelete: (title: String, items: [VideoItem])?

    var body: some View {
        let items = store.items.filter { $0.videoFilePath != nil }
        let watched = items.filter { $0.watchProgressFraction >= 0.9 }
        let old = items.filter { $0.dateAdded < Date().addingTimeInterval(-30 * 86_400) }
        let fromMac = items.filter(sync.cameFromMac)

        List {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text(size(items)).font(.largeTitle.weight(.semibold))
                        .contentTransition(.numericText())
                        .animation(.snappy, value: items.count)
                    Text("\(items.count) videos · \(ByteCountFormatter.string(fromByteCount: free, countStyle: .file)) free on this iPhone")
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            }

            Section {
                NavigationLink { OptimizeStorageView() } label: {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Optimize Storage")
                            Text("Shrink videos without deleting them").font(.caption).foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: "wand.and.sparkles").foregroundStyle(Color.green)
                    }
                }
            } header: {
                Text("Optimize")
            }

            Section {
                cleanupRow("Watched Videos", systemImage: "checkmark.circle", items: watched,
                           detail: "Watched to the end")
                cleanupRow("Older Than a Month", systemImage: "calendar.badge.clock", items: old,
                           detail: "Added more than 30 days ago")
                cleanupRow("From the Mac", systemImage: "desktopcomputer", items: fromMac,
                           detail: "Brought over by Mac Sync")
            } header: {
                Text("Quick Clean Up")
            }

            Section {
                ForEach(channels(items), id: \.name) { channel in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(channel.name).lineLimit(1)
                            Text("\(channel.items.count) video\(channel.items.count == 1 ? "" : "s")")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(size(channel.items)).foregroundStyle(.secondary).monospacedDigit()
                    }
                    .swipeActions {
                        Button("Delete", role: .destructive) {
                            pendingDelete = ("all of \(channel.name)", channel.items)
                        }
                    }
                }
            } header: {
                Text("By Channel")
            } footer: {
                Text("Swipe a channel to delete its videos. Copies on your Mac aren't affected.")
            }
        }
        .navigationTitle("Free Up Space")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
        }
        .confirmationDialog(
            "Delete \(pendingDelete?.title ?? "")?",
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            titleVisibility: .visible
        ) {
            if let pendingDelete {
                Button("Delete \(pendingDelete.items.count) Video\(pendingDelete.items.count == 1 ? "" : "s") (\(size(pendingDelete.items)))",
                       role: .destructive) {
                    sync.delete(pendingDelete.items)
                }
            }
        } message: {
            Text("They're removed from this iPhone; the Mac keeps its copies. Videos from the Mac won't be sent again.")
        }
    }

    @ViewBuilder
    private func cleanupRow(_ title: String, systemImage: String, items: [VideoItem], detail: String) -> some View {
        Button {
            pendingDelete = (title.lowercased(), items)
        } label: {
            HStack {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title).foregroundStyle(Color.primary)
                        Text(items.isEmpty ? detail : "\(items.count) · \(detail)").font(.caption).foregroundStyle(Color.secondary)
                    }
                } icon: {
                    Image(systemName: systemImage).foregroundStyle(Color.accentColor)
                }
                Spacer()
                Text(items.isEmpty ? "None" : size(items)).foregroundStyle(items.isEmpty ? Color.secondary : Color.red).monospacedDigit()
            }
        }
        .disabled(items.isEmpty)
    }

    private var free: Int64 { PhoneSyncService.freeSpace(at: store.root) }

    private func size(_ items: [VideoItem]) -> String {
        LibraryView.size(of: items)
    }

    private func channels(_ items: [VideoItem]) -> [(name: String, items: [VideoItem], bytes: Int64)] {
        Dictionary(grouping: items, by: \.uploader)
            .map { name, items in
                (name, items, items.reduce(Int64(0)) { $0 + ($1.videoFileSize ?? PhoneSyncService.size(of: $1.videoFilePath ?? "")) })
            }
            .sorted { $0.bytes > $1.bytes }
    }
}
