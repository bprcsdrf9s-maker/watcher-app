import SwiftUI

/// Movies and episodes saved on this device, to watch without internet.
struct DownloadsView: View {
    @Environment(AppModel.self) private var model
    @AppStorage(Downloads.wifiOnlyKey) private var wifiOnly = true
    private var downloads: Downloads { Downloads.shared }

    private var visible: [DownloadItem] { downloads.visibleItems(for: model.activeProfileId) }
    @State private var confirmCleanup = false
    private var unassigned: [DownloadItem] {
        let owners = Set(model.profiles.map(\.id))
        return downloads.items.filter { item in
            guard let owner = item.profileId else { return true }
            return !owners.contains(owner)
        }
    }

    var body: some View {
        List {
            if visible.isEmpty {
                EmptyStateView(symbol: "arrow.down.circle", title: "No downloads yet",
                               message: "On a movie's page, open ••• and choose Download. For a show, press and hold an episode. Downloads play without internet.")
                    .listRowBackground(Color.clear)
            } else {
                Section {
                    ForEach(visible) { item in
                        DownloadRow(item: item)
                            .contentShape(Rectangle())
                            .onTapGesture { tap(item) }
                            .swipeActions {
                                Button(role: .destructive) { downloads.remove(item) } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                            .contextMenu {
                                if item.state == .done {
                                    Button { downloads.play(item, model: model) } label: { Label("Play", systemImage: "play.fill") }
                                    Button { downloads.play(item, model: model, restart: true) } label: {
                                        Label("Start Over", systemImage: "arrow.counterclockwise")
                                    }
                                }
                                if item.state == .failed {
                                    Button { downloads.retry(item, model: model) } label: {
                                        Label("Try Again", systemImage: "arrow.clockwise")
                                    }
                                }
                                Button(role: .destructive) { downloads.remove(item) } label: {
                                    Label(item.state == .downloading ? "Cancel Download" : "Delete", systemImage: "trash")
                                }
                            }
                    }
                } footer: {
                    Text(storageLine)
                }
            }

            Section {
                if !unassigned.isEmpty {
                    Button("Remove unassigned downloads…", role: .destructive) { confirmCleanup = true }
                        .confirmationDialog("Delete offline files with no current profile?", isPresented: $confirmCleanup) {
                            Button("Delete unassigned files", role: .destructive) {
                                for item in unassigned { downloads.remove(item) }
                            }
                        } message: {
                            Text("This removes local copies from removed profiles or older installs. You will need to download them again.")
                        }
                }
                Toggle("Download on Wi-Fi Only", isOn: $wifiOnly)
            } footer: {
                Text("Watcher prefers 1080p or lower up to 8 GB. It may select a file up to 20 GB or one without a listed size. Downloads keep going when you leave the app. Changing Wi-Fi Only applies to downloads you start afterward.")
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .navigationTitle("Downloads")
    }

    private var storageLine: String {
        let total = visible.filter { $0.state == .done }.reduce(Int64(0)) { $0 + $1.receivedBytes }
        let used = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
        guard let free = DownloadFiles.freeBytes else { return "Using \(used)" }
        return "Using \(used) · \(ByteCountFormatter.string(fromByteCount: free, countStyle: .file)) free on this device"
    }

    private func tap(_ item: DownloadItem) {
        switch item.state {
        case .done: downloads.play(item, model: model)
        case .failed: downloads.retry(item, model: model)
        case .downloading: break
        }
    }
}

private struct DownloadRow: View {
    let item: DownloadItem
    @AppStorage(Downloads.wifiOnlyKey) private var wifiOnly = true

    /// Not started, Wi-Fi only, and on cellular: it's waiting, not stuck.
    private var waitingForWiFi: Bool {
        item.receivedBytes == 0 && wifiOnly && Connectivity.shared.cellular
    }

    var body: some View {
        HStack(spacing: 14) {
            RemoteImage(url: item.poster, placeholderText: item.name)
                .frame(width: 56, height: 84)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            VStack(alignment: .leading, spacing: 5) {
                Text(item.name).font(.headline).lineLimit(2)
                if let line = item.episodeLine {
                    Text(line).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                }
                status
            }
            Spacer(minLength: 4)
            icon
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var status: some View {
        switch item.state {
        case .downloading where waitingForWiFi:
            Label("Waiting for Wi-Fi", systemImage: "wifi")
                .font(.caption).foregroundStyle(.secondary)
        case .downloading:
            VStack(alignment: .leading, spacing: 4) {
                ProgressLine(value: max(0.02, item.progress))
                Text(progressText).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        case .done:
            Text([item.edition?.label, item.quality, ByteCountFormatter.string(fromByteCount: item.receivedBytes, countStyle: .file)]
                .compactMap { $0 }.joined(separator: " · "))
                .font(.caption).foregroundStyle(.secondary)
        case .failed:
            Text((item.error ?? "Couldn't download.") + " Tap to try again.")
                .font(.caption).foregroundStyle(.orange)
        }
    }

    private var progressText: String {
        let got = ByteCountFormatter.string(fromByteCount: item.receivedBytes, countStyle: .file)
        guard item.expectedBytes > 0 else { return "\(got) downloaded" }
        let total = ByteCountFormatter.string(fromByteCount: item.expectedBytes, countStyle: .file)
        return "\(got) of \(total)"
    }

    @ViewBuilder private var icon: some View {
        switch item.state {
        case .done:
            Image(systemName: "play.fill")
                .font(.footnote.weight(.bold))
                .frame(width: 36, height: 36)
                .background(Color.white.opacity(0.12), in: Circle())
        case .downloading where waitingForWiFi:
            Image(systemName: "pause.circle").foregroundStyle(.secondary)
        case .downloading:
            ProgressView().tint(Theme.accent)
        case .failed:
            Image(systemName: "arrow.clockwise").foregroundStyle(.orange)
        }
    }
}
