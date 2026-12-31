import SwiftUI
import UIKit

struct StreamPickerView: View {
    let target: StreamTarget
    var restart = false

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @AppStorage(Pref.resumeAutomatically) private var resumeDefault = true
    @AppStorage(Pref.onlyWorkingStreams) private var onlyWorking = true
    @State private var streams = StreamsModel()
    @State private var resume = true
    @State private var revealAll = false
    @State private var checkingBest = false
    @Environment(\.scenePhase) private var phase

    private var showAll: Bool { !onlyWorking || revealAll }

    private var loadingCount: Int { streams.groups.filter(\.loading).count }

    private var resumeAt: Double? {
        model.savedPosition(for: target)
    }

    var body: some View {
        NavigationStack {
            List {
                if let resumeAt {
                    Section {
                        Toggle(isOn: $resume) {
                            Label("Resume from \(Format.clock(resumeAt))", systemImage: "clock.arrow.circlepath")
                        }
                    }
                }

                if let missing = streams.missingChoice, let alternative = streams.edition {
                    Button("Use \(alternative.label) instead of unavailable \(missing.label)") {
                        EditionChoice.shared.pick(alternative, for: target.meta.id)
                    }
                }
                if streams.editions.count > 1 {
                    Section {
                        Picker(selection: Binding(
                            get: { streams.edition ?? .theatrical },
                            set: { EditionChoice.shared.pick($0, for: target.meta.id) }
                        )) {
                            ForEach(streams.editions) { Text($0.label).tag($0) }
                        } label: {
                            Label("Version", systemImage: "film.stack")
                        }
                        .pickerStyle(.menu)
                    } footer: {
                        Text("This title comes in more than one cut. Play uses the one you pick here from now on.")
                    }
                }

                if let best = streams.best {
                    Section {
                        Button {
                            checkingBest.toggle()
                        } label: {
                            HStack {
                                Image(systemName: "play.circle.fill").font(.title2)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(checkingBest ? "Cancel Stream Check" : "Play Best Match").font(.headline)
                                    Text(StreamInfo.headline(best))
                                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    if let why = BestStream.targetReason {
                                        Text(why).font(.caption2).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                }

                if loadingCount > 0 {
                    Section {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text(loadingCount == 1 ? "Checking 1 more addon…" : "Checking \(loadingCount) addons…")
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                ForEach(streams.groups) { group in
                    let list = streams.visible(group, showAll: showAll)
                    if !list.isEmpty || (showAll && group.failed) {
                        Section {
                            if group.failed {
                                Label("Couldn't reach this addon.", systemImage: "wifi.exclamationmark")
                                    .foregroundStyle(.secondary)
                            }
                            ForEach(list) { stream in
                                StreamRow(stream: stream)
                                    .contentShape(Rectangle())
                                    .onTapGesture { play(stream, engine: nil) }
                                    .contextMenu { menu(for: stream) }
                            }
                        } header: {
                            Text(group.addon.manifest.name)
                        }
                    }
                }

                if streams.allLoaded && onlyWorking {
                    let hidden = streams.hiddenCount(showAll: showAll)
                    if hidden > 0 || revealAll {
                        Section {
                            Button(revealAll ? "Show only working streams" : "Show \(hidden) hidden stream\(hidden == 1 ? "" : "s")") {
                                withAnimation { revealAll.toggle() }
                            }
                        } footer: {
                            Text("Hidden: torrent-only results, debrid results that still need downloading, links that open outside the app, and streams that failed to play in the last 7 days.")
                        }
                    }
                }

                if streams.started && streams.groups.isEmpty {
                    if model.usesWatcherAccount {
                        EmptyStateView(symbol: "antenna.radiowaves.left.and.right.slash", title: "Nothing to stream from yet",
                                       message: "Add a source once and every title starts with one tap.",
                                       actionTitle: "Set Up Streaming") {
                            dismiss()
                            // After this sheet has gone, so the setup sheet has somewhere to present from.
                            Task { @MainActor in
                                try? await Task.sleep(for: .milliseconds(500))
                                model.showStreamSetup = true
                            }
                        }
                        .listRowBackground(Color.clear)
                    } else {
                        EmptyStateView(symbol: "antenna.radiowaves.left.and.right.slash", title: "No stream addons",
                                       message: "Add a stream addon to your Stremio account, then pull to refresh on Home.")
                    }
                } else if streams.allLoaded && !streams.groups.isEmpty
                            && streams.groups.allSatisfy({ streams.visible($0, showAll: showAll).isEmpty }) {
                    EmptyStateView(symbol: "film.stack", title: "No working streams",
                                   message: showAll ? "Your addons didn't return anything for this one."
                                                    : "Nothing that plays right away. Try again later, or show the hidden streams.",
                                   actionTitle: !showAll && streams.hiddenCount(showAll: false) > 0 ? "Show Hidden Streams" : nil) {
                        withAnimation { revealAll = true }
                    }
                    .listRowBackground(Color.clear)
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle(target.meta.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if let subtitle = target.subtitle {
                    ToolbarItem(placement: .principal) {
                        VStack(spacing: 0) {
                            Text(target.meta.name).font(.headline).lineLimit(1)
                            Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .onAppear { resume = !restart && resumeDefault }
        .task {
            // The list Play or the title page fetched a moment ago, when there is one.
            streams = StreamPrefetch.shared.model(for: target, addons: model.addons)
            await streams.load(addons: model.addons, for: target)
        }
        .onChange(of: phase) { _, next in if next == .background { checkingBest = false } }
        .task(id: checkingBest) {
            guard checkingBest else { return }
            let accountKey = model.currentAccount?.key
            let profile = model.activeProfileId
            let selected = EditionChoice.shared.picked(for: target.meta.id)
            await UpNext.prepareBestMatch(target, streams: streams)
            guard !Task.isCancelled, checkingBest else { return }
            checkingBest = false
            guard phase == .active, accountKey == model.currentAccount?.key,
                  profile == model.activeProfileId,
                  selected == EditionChoice.shared.picked(for: target.meta.id) else { return }
            guard let match = streams.best else {
                model.notice = "No working match found. Choose another stream."
                return
            }
            play(match, engine: nil, best: true)
        }
    }

    @ViewBuilder
    private func menu(for stream: StreamItem) -> some View {
        if stream.playURL != nil {
            Button { play(stream, engine: .apple) } label: { Label("Play with Apple Engine", systemImage: "play.rectangle") }
            Button { play(stream, engine: .mpv) } label: { Label("Play with Universal Engine", systemImage: "play.square.stack") }
            Divider()
            Button { openExternal(stream, scheme: .infuse) } label: { Label("Open in Infuse", systemImage: "arrow.up.forward.app") }
            Button { openExternal(stream, scheme: .vlc) } label: { Label("Open in VLC", systemImage: "arrow.up.forward.app") }
            Button {
                UIPasteboard.general.url = stream.playURL
            } label: { Label("Copy Link", systemImage: "link") }
            if !target.meta.isLive, target.video?.isUpcoming != true {
                Divider()
                Button {
                    Downloads.shared.start(stream, for: target, model: model)
                } label: {
                    let size = DownloadFiles.listedBytes(stream).map { " (\(ByteCountFormatter.string(fromByteCount: $0, countStyle: .file)))" } ?? ""
                    Label("Download\(size)", systemImage: "arrow.down.circle")
                }
            }
        } else if let url = stream.openURL {
            Button { openURL(url) } label: { Label("Open", systemImage: "safari") }
        }
    }

    private enum External { case infuse, vlc }

    private func openExternal(_ stream: StreamItem, scheme: External) {
        guard let url = stream.playURL else { return }
        let encoded = AddonClient.encode(url.absoluteString)
        let link: String
        switch scheme {
        case .infuse: link = "infuse://x-callback-url/play?url=\(encoded)"
        case .vlc: link = "vlc-x-callback://x-callback-url/stream?url=\(encoded)"
        }
        if let u = URL(string: link) { openURL(u) }
    }

    /// `best`: Watcher picked it (Play Best Match), so a better one may still take over. One picked by hand stays.
    private func play(_ stream: StreamItem, engine: PlayerEngine?, best: Bool = false) {
        checkingBest = false
        // A game that hasn't started yet never plays early.
        guard !target.meta.startsLater else { return }
        guard let url = stream.playURL else {
            if let open = stream.openURL { openURL(open) }
            return
        }
        let addons = model.addons
        let type = target.meta.type
        let videoId = target.videoId
        let filename = stream.filename
        let size = stream.videoSize
        var request = PlaybackRequest(
            url: url,
            headers: stream.requestHeaders,
            title: target.meta.name,
            subtitle: target.subtitle,
            filenameHint: stream.filename,
            startAt: resume ? (resumeAt ?? 0) : 0,
            seed: target.meta.isLive ? nil : LibrarySeed(target.meta),
            videoId: videoId,
            nextVideoId: target.nextVideoId,
            nextTarget: target.nextTarget,
            subtitleLoader: {
                await AddonClient.subtitles(addons: addons, type: type, videoId: stream.sourceVideoId ?? videoId,
                                            filename: filename, videoSize: size)
            }
        )
        request.isLive = target.meta.isLive
        request.edition = target.meta.isLive ? nil : Edition.of(stream)
        request.stream = stream
        request.target = target
        request.isAutomatic = best
        request.streams = streams
        // When the file was already opened (Best Match checks the leading ones), its contents pick the player.
        request.probe = ProbeCache.shared.file(for: stream)
        // An episode its addon renamed: this device's save moves to the new id once playback starts.
        if let old = target.savedVideoId, old != videoId { request.renamedFrom = old }
        PlayerPresenter.shared.play(request, engine: engine)
    }
}

struct StreamRow: View {
    let stream: StreamItem

    var body: some View {
        let info = StreamInfo(stream)
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if info.isCached {
                    Image(systemName: "bolt.fill").font(.caption).foregroundStyle(Theme.accent)
                }
                Text(StreamInfo.headline(stream))
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
                Spacer(minLength: 4)
                if let container = info.container { Chip(text: container) }
            }
            let chips = info.badges
            if !chips.isEmpty || info.size != nil {
                HStack(spacing: 5) {
                    ForEach(Array(chips.enumerated()), id: \.offset) { i, chip in
                        Chip(text: chip, highlighted: i == 0 && info.resolution != nil)
                    }
                    if let size = info.size {
                        Text(size).font(.caption2.weight(.medium)).foregroundStyle(.secondary)
                    }
                }
            }
            if !stream.details.isEmpty {
                Text(stream.details)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(4)
            }
            if stream.fit == .other {
                Text("This file is named after another title or episode.")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
            if !stream.isPlayableInApp {
                Text(stream.openURL != nil ? "Opens outside the app" : "Torrent only. Needs a debrid service to play here.")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
        }
        .padding(.vertical, 4)
        .opacity(stream.isPlayableInApp || stream.openURL != nil ? 1 : 0.45)
    }
}
