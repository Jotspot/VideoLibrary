import SwiftUI

/// Settings › iPhone: pair phones, and choose what each keeps from the open library.
struct IPhoneSettingsView: View {
    @Environment(SyncHost.self) private var host
    @Environment(LibraryStore.self) private var store
    @State private var pairing = false
    @State private var forgetting: SyncPeer?

    var body: some View {
        Form {
            Section {
                if host.peers.isEmpty {
                    Text("Pair an iPhone running VideoLibrary to sync watch progress, send it videos from this Mac, and receive the videos it downloads.")
                        .foregroundStyle(.secondary)
                }
                ForEach(host.peers) { peer in
                    HStack {
                        Image(systemName: "iphone")
                        VStack(alignment: .leading) {
                            Text(peer.name)
                            Text(status(for: peer)).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Forget…") { forgetting = peer }
                    }
                }
                Button("Pair iPhone…") {
                    host.beginPairing()
                    pairing = true
                }
                if let error = host.listenerError {
                    Text("Sync isn't available: \(error)").font(.caption).foregroundStyle(.red)
                }
            } header: {
                Text("Paired iPhones")
            } footer: {
                Text("Sync runs whenever VideoLibrary is open on both devices nearby, over Wi-Fi or directly between them (like AirDrop).")
            }

            ForEach(host.peers) { peer in
                SyncRulesSection(peer: peer)
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $pairing, onDismiss: { host.endPairing() }) {
            PairingSheet()
        }
        .confirmationDialog("Forget \(forgetting?.name ?? "")?",
                            isPresented: Binding(get: { forgetting != nil }, set: { if !$0 { forgetting = nil } })) {
            Button("Forget", role: .destructive) {
                if let forgetting { host.forget(forgetting) }
            }
        } message: {
            Text("It stops syncing until you pair it again. Videos already on it stay there.")
        }
    }

    private func status(for peer: SyncPeer) -> String {
        if let activity = host.activity[peer.id] { return activity }
        guard let seen = peer.lastSeen else { return "Not synced yet" }
        return "Last synced \(seen.formatted(.relative(presentation: .named)))"
    }
}

/// What one phone keeps from the open library.
private struct SyncRulesSection: View {
    @Environment(LibraryStore.self) private var store
    let peer: SyncPeer

    var body: some View {
        let _ = store.syncSelectionVersion
        let selection = store.syncSelection(for: peer.id, in: store.selectedLibraryID)
        let kept = SyncMerge.selectedIDs(selection, in: store.items)
        let size = store.items.filter { kept.contains($0.ytdlpID) }
            .reduce(Int64(0)) { $0 + ($1.videoFileSize ?? 0) }

        Section {
            Picker("Newest unwatched videos", selection: binding(selection, \.newestUnwatched)) {
                Text("Off").tag(0)
                ForEach([5, 10, 20, 50], id: \.self) { Text("\($0)").tag($0) }
            }
            Picker("Everything added in the last", selection: binding(selection, \.recentDays)) {
                Text("Off").tag(0)
                Text("1 day").tag(1)
                Text("3 days").tag(3)
                Text("Week").tag(7)
                Text("2 weeks").tag(14)
                Text("Month").tag(30)
            }
            Toggle("Videos in progress", isOn: binding(selection, \.continueWatching))
            if !selection.channels.isEmpty {
                LabeledContent("Channels") {
                    Text(selection.channels.sorted().joined(separator: ", ")).multilineTextAlignment(.trailing)
                }
                Picker("Videos per channel", selection: binding(selection, \.channelLimit)) {
                    Text("All").tag(0)
                    ForEach([1, 3, 5, 10, 25], id: \.self) { Text("Newest \($0)").tag($0) }
                }
            }
            Toggle("Remove once watched", isOn: binding(selection, \.skipWatched))
            Picker("Use at most", selection: Binding(
                get: { Int(selection.maxBytes / 1_000_000_000) },
                set: { gb in
                    var updated = selection
                    updated.maxBytes = Int64(gb) * 1_000_000_000
                    updated.updatedAt = Date()
                    store.setSyncSelection(updated, for: peer.id, in: store.selectedLibraryID)
                })) {
                Text("No limit").tag(0)
                ForEach([2, 5, 10, 20, 50, 100], id: \.self) { Text("\($0) GB").tag($0) }
            }
            if !selection.videoIDs.isEmpty {
                LabeledContent("Sent one by one", value: "\(selection.videoIDs.count)")
            }
            LabeledContent("Keeping", value: "\(kept.count) video\(kept.count == 1 ? "" : "s") · \(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))")
        } header: {
            Text("On \(peer.name) from \(store.selectedLibrary.name)")
        } footer: {
            Text("Send single videos with “Send to \(peer.name)” in a video's right-click menu, or select several and use the button in the bar. These rules can also be changed on the iPhone.")
        }
    }

    private func binding<Value>(_ selection: SyncSelection, _ keyPath: WritableKeyPath<SyncSelection, Value>) -> Binding<Value> {
        Binding(
            get: { selection[keyPath: keyPath] },
            set: { value in
                var updated = selection
                updated[keyPath: keyPath] = value
                updated.updatedAt = Date()
                store.setSyncSelection(updated, for: peer.id, in: store.selectedLibraryID)
            }
        )
    }
}

private struct PairingSheet: View {
    @Environment(SyncHost.self) private var host
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 18) {
            if let paired = host.justPaired {
                Image(systemName: "checkmark.circle.fill").font(.system(size: 44)).foregroundStyle(.green)
                Text("Paired with \(paired.name)").font(.title3.weight(.semibold))
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            } else if let code = host.pairingCode, let qr = host.pairingQRText {
                Text("Pair an iPhone").font(.title3.weight(.semibold))
                Text("On the iPhone, open VideoLibrary › Settings › Mac Sync › Pair with a Mac, then scan this code or type the one below.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                QRCodeView(text: qr).frame(width: 200, height: 200)
                Text(code)
                    .font(.system(.title2, design: .monospaced).weight(.semibold))
                    .textSelection(.enabled)
                Text("The code works once and expires in 5 minutes.").font(.caption).foregroundStyle(.secondary)
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            } else {
                Text("Pairing ended").font(.title3.weight(.semibold))
                Text("The code expired or too many wrong codes were tried.").foregroundStyle(.secondary)
                HStack {
                    Button("Close") { dismiss() }
                    Button("New Code") { host.beginPairing() }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(28)
        .frame(width: 380)
    }
}
