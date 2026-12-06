import SwiftUI
import UIKit

/// Optimize Storage: re-encode videos as HEVC (optionally at a smaller size)
/// to save space without deleting anything. Shows the estimated saving per
/// video and in total before anything changes; the work itself runs in
/// `CompressionQueue` (also shown in the Downloads tab).
///
/// Opened from Free Up Space / Settings › Storage (all videos), or from the
/// library's selection bar and a video's menu (`limitedTo` those videos).
struct OptimizeStorageView: View {
    var limitedTo: Set<UUID>? = nil

    @Environment(PhoneLibraryStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @AppStorage("optimizeStorageTarget") private var target: VideoCompressor.Target = .same
    @State private var plans: [UUID: VideoCompressor.Plan] = [:]
    @State private var planning = false
    @State private var excluded: Set<UUID> = []
    @State private var confirm = false
    private var queue: CompressionQueue { .shared }

    private var candidates: [(item: VideoItem, plan: VideoCompressor.Plan)] {
        store.items.compactMap { item in plans[item.id].map { (item, $0) } }
            // Chosen by hand: anything that gets smaller; otherwise only clear wins.
            .filter { limitedTo == nil ? $0.plan.worthIt : $0.plan.savedBytes > 1_000_000 }
            .filter { !queue.isPending($0.item.id) }
            .sorted { $0.plan.savedBytes > $1.plan.savedBytes }
    }

    private var chosen: [(item: VideoItem, plan: VideoCompressor.Plan)] {
        candidates.filter { !excluded.contains($0.item.id) }
    }

    var body: some View {
        let chosen = chosen
        let saving = chosen.reduce(Int64(0)) { $0 + $1.plan.savedBytes }
        let before = chosen.reduce(Int64(0)) { $0 + $1.plan.sourceBytes }
        List {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Estimated space saved").font(.subheadline).foregroundStyle(.secondary)
                    Text(planning && plans.isEmpty ? "…" : Self.format(saving))
                        .font(.largeTitle.weight(.bold)).foregroundStyle(.green)
                        .contentTransition(.numericText(value: Double(saving)))
                        .animation(.snappy, value: saving)
                    if before > 0 {
                        Text("\(chosen.count) video\(chosen.count == 1 ? "" : "s"): \(Self.format(before)) → about \(Self.format(before - saving))")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
            }

            Section {
                Picker("Size", selection: $target) {
                    ForEach(VideoCompressor.Target.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
            } footer: {
                Text("\(target.detail) Videos are converted to HEVC, which iPhones and Macs play natively. Captions, thumbnails and watch progress are kept; your Mac's copies aren't touched.")
            }

            if !queue.jobs.isEmpty {
                Section("Compressing") { CompressionStatus() }
            }

            Section {
                if planning && candidates.isEmpty {
                    HStack { ProgressView(); Text("Checking your videos…").foregroundStyle(.secondary) }
                } else if candidates.isEmpty {
                    Text(limitedTo == nil
                         ? "Nothing to optimize at this size: your videos are already compact."
                         : "These videos are already compact at this size.")
                        .foregroundStyle(.secondary)
                }
                ForEach(candidates, id: \.item.id) { entry in
                    row(entry.item, entry.plan)
                }
            } header: {
                Text("Videos")
            } footer: {
                if !candidates.isEmpty {
                    Text("Tap a video to leave it out. Estimates are approximate; a video is only replaced if the new file is smaller.")
                }
            }
            Color.clear.frame(height: 40).listRowBackground(Color.clear)
        }
        .navigationTitle("Optimize Storage")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if limitedTo != nil {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
            }
        }
        .safeAreaInset(edge: .bottom) {
            Button { confirm = true } label: {
                Text(chosen.isEmpty ? "Nothing to Compress" : "Compress \(chosen.count) Video\(chosen.count == 1 ? "" : "s") · Save ~\(Self.format(saving))")
                    .font(.headline).frame(maxWidth: .infinity).padding(.vertical, 6)
            }
            .buttonStyle(.glassProminent)
            .disabled(chosen.isEmpty)
            .padding(.horizontal).padding(.bottom, 8)
        }
        .task(id: target) { await makePlans() }
        .confirmationDialog("Compress \(chosen.count) video\(chosen.count == 1 ? "" : "s")?", isPresented: $confirm,
                            titleVisibility: .visible) {
            Button("Compress (saves about \(Self.format(saving)))") {
                queue.add(chosen)
                excluded = []
            }
        } message: {
            Text(BackgroundKeepAlive.isEnabled
                 ? "Each video is replaced by a smaller copy. It keeps going if you leave the app (Keep Running in the Background is on); progress is also in the Downloads tab."
                 : "Each video is replaced by a smaller copy. Keep VideoLibrary open while it works (the screen stays on); progress is also in the Downloads tab. Turn on Settings › Downloads › Keep Running in the Background to let it continue after leaving the app.")
        }
    }

    private func row(_ item: VideoItem, _ plan: VideoCompressor.Plan) -> some View {
        let included = !excluded.contains(item.id)
        return Button {
            if included { excluded.insert(item.id) } else { excluded.remove(item.id) }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: included ? "checkmark.circle.fill" : "circle")
                    .font(.title3).foregroundStyle(included ? Color.accentColor : Color.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title).lineLimit(2).foregroundStyle(Color.primary)
                    Text("\(Self.format(plan.sourceBytes)) → ~\(Self.format(plan.estimatedBytes))\(plan.downscaled ? " · \(min(plan.width, plan.height))p" : "")")
                        .font(.caption).foregroundStyle(Color.secondary).monospacedDigit()
                }
                Spacer()
                Text("−\(Self.format(plan.savedBytes))").font(.subheadline.weight(.semibold)).monospacedDigit()
                    .foregroundStyle(included ? Color.green : Color.secondary)
            }
        }
    }

    private func makePlans() async {
        planning = true
        defer { planning = false }
        plans = [:]
        let target = target
        let videos = store.items.filter { item in
            guard let path = item.videoFilePath, limitedTo?.contains(item.id) ?? true else { return false }
            return ["mp4", "m4v", "mov"].contains((path as NSString).pathExtension.lowercased())
        }
        for item in videos {
            guard !Task.isCancelled, let path = item.videoFilePath else { return }
            if let plan = await VideoCompressor.plan(path: path, target: target) { plans[item.id] = plan }
        }
    }

    static func format(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

/// The compression queue's progress (Optimize Storage and the Downloads tab).
struct CompressionStatus: View {
    private var queue: CompressionQueue { .shared }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let current = queue.current {
                Text(current.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                ProgressView(value: queue.overallFraction)
                Text(["\(queue.pendingCount) left", "\(Int(current.fraction * 100))% of this video",
                      queue.savedTotal > 0 ? "saved \(OptimizeStorageView.format(queue.savedTotal))" : nil,
                      "~\(OptimizeStorageView.format(queue.estimatedRemaining)) to go"]
                        .compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            } else if queue.isWorking {
                Label("Waiting for the app to be open (\(queue.pendingCount) left)", systemImage: "pause.circle")
                    .font(.subheadline)
            } else {
                Label("Saved \(OptimizeStorageView.format(queue.savedTotal))", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            }
            ForEach(queue.jobs) { job in
                if case .failed(let reason) = job.state {
                    Text("\(job.title): \(reason)").font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack {
                if queue.isWorking {
                    Button("Stop", role: .destructive) { queue.stopAll() }
                } else {
                    Button("Clear") { queue.clearFinished() }
                }
            }
            .buttonStyle(.bordered).controlSize(.small)
        }
        .padding(.vertical, 2)
    }
}
