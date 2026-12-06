import SwiftUI

/// Libraries on this iPhone: the built-in one and folders picked in Files
/// (including USB drives). Each uses the Mac's layout.
struct LibrariesView: View {
    @Environment(PhoneLibraries.self) private var libraries
    @Environment(PhoneLibraryStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var picking = false
    @State private var error: String?
    @State private var renaming: PhoneLibraries.Location?
    @State private var newName = ""
    @State private var copyingAll: (done: Int, total: Int)?

    var body: some View {
        List {
            Section {
                ForEach(libraries.locations) { location in
                    let offline = libraries.unavailable.contains(location.id)
                    Button {
                        if libraries.open(location.id) { dismiss() } else { error = "“\(location.name)” can't be reached. Connect the drive and try again." }
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: location.isBuiltIn ? "iphone" : (offline ? "externaldrive.badge.xmark" : "externaldrive"))
                                .font(.title3).frame(width: 30)
                                .foregroundStyle(offline ? Color.secondary : Color.accentColor)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(location.name).foregroundStyle(.primary)
                                Text(location.isBuiltIn ? "Built in" : (offline ? "Drive not connected" : "Folder in Files"))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if location.id == libraries.currentID { Image(systemName: "checkmark").foregroundStyle(.tint) }
                        }
                    }
                    .swipeActions {
                        if !location.isBuiltIn {
                            Button("Remove", role: .destructive) { libraries.remove(location) }
                            Button("Rename") { newName = location.name; renaming = location }.tint(.gray)
                        }
                    }
                    .contextMenu {
                        if location.id != libraries.currentID, !offline, !store.items.isEmpty {
                            Button { copyAll(to: location) } label: {
                                Label("Copy All Videos Here from “\(libraries.current.name)”", systemImage: "square.on.square")
                            }
                        }
                    }
                }
            } footer: {
                Text("Removing a library here only forgets it; its videos stay in the folder.")
            }

            Section {
                Button { picking = true } label: { Label("Add a Folder or Drive…", systemImage: "folder.badge.plus") }
            } footer: {
                Text("Pick a folder in Files: on this iPhone, in iCloud Drive, or on a USB drive (APFS or exFAT). A VideoLibrary folder from the Mac opens as it is, and a folder filled here opens on the Mac.")
            }

            if let copyingAll {
                Section {
                    ProgressView(value: Double(copyingAll.done), total: Double(max(copyingAll.total, 1))) {
                        Text("Copying \(copyingAll.done) of \(copyingAll.total)…")
                    }
                }
            }
            if let error { Section { Text(error).foregroundStyle(.orange) } }
        }
        .navigationTitle("Libraries")
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
            do {
                try libraries.add(folder: try result.get())
                error = nil
            } catch {
                self.error = "That folder can't be used: \(error.localizedDescription)"
            }
        }
        .alert("Rename Library", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $newName)
            Button("Save") { if let renaming { libraries.rename(renaming, to: newName) } }
            Button("Cancel", role: .cancel) {}
        }
        .task {
            while !Task.isCancelled {
                libraries.refreshAvailability()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private func copyAll(to target: PhoneLibraries.Location) {
        let items = store.items.filter { $0.status == .downloaded }
        copyingAll = (0, items.count)
        Task {
            defer { copyingAll = nil }
            do {
                try await libraries.copy(items, to: target) { done in copyingAll = (done, items.count) }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
