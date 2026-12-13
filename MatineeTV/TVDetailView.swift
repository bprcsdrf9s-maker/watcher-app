import SwiftUI

/// A movie or series page: art across the screen, Play and Library buttons, then seasons and episodes.
struct TVDetailView: View {
    let preview: MetaItem
    let autoplayVideoId: String?
    var startAtBeginning = false

    @Environment(AppModel.self) private var model
    /// Read here so the Play/Resume label follows the setting.
    @AppStorage(Pref.resumeAutomatically) private var resumeOn = true

    @State private var meta: MetaItem?
    @State private var loaded = false
    @State private var season = 1
    @State private var target: StreamTarget?
    @State private var quick: StreamTarget?
    @State private var restart = false
    private func playTitle(_ choice: StreamTarget, fromStart: Bool = false) {
        restart = fromStart
        if Pref.manual || choice.video?.isUpcoming == true || choice.meta.startsLater || kickoff != nil { target = choice }
        else { quick = choice }
    }

    @State private var didAutoplay = false
    @State private var similar: [MetaItem] = []
    @State private var people: [Person] = []
    @State private var showSummary = false
    @FocusState private var playFocused: Bool

    private var current: MetaItem { meta ?? TitleDetails.shared.enriched(preview) }
    private var entry: LibraryEntry? { model.entry(for: preview.id) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 40) {
                header
                if current.hasEpisodes { episodes }
                if !people.isEmpty { TVCastRow(people: people) }
                if !similar.isEmpty {
                    TVPosterRow(title: "More Like This", items: similar)
                }
            }
            .padding(.bottom, 80)
        }
        .background { TVBackdrop(meta: current, dim: 0.6) }
        .fullScreenCover(item: $target) { t in
            TVStreamPickerView(target: t, restart: restart)
        }
        .overlay {
            if let choice = quick {
                QuickLaunch(target: choice, restart: restart, cancel: { quick = nil }, choose: {
                    quick = nil
                    target = choice
                }).id(choice.id)
            }
        }
        .task { await load() }
        .task(id: loaded) {
            guard loaded, similar.isEmpty else { return }
            let known = Set(model.library.filter { $0.isWatched || $0.isInLibrary }.map(\.id))
                .union(NotInterested.ids(profile: model.activeProfileId))
            similar = await TasteRecommender.similar(to: current, known: known)
        }
        .task(id: loaded) {
            guard loaded, people.isEmpty else { return }
            people = await People.shared.castAndCrew(for: current)
        }
        .onAppear { playFocused = true }
    }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 20) {
            WatcherTitle(meta: current, size: 68, logoHeight: 174)
                .frame(maxWidth: 700, alignment: .leading)

            let line = TVText.metaLine(current)
            if !line.isEmpty {
                Text(line).font(.callout.weight(.medium)).foregroundStyle(.secondary)
            }
            if let kickoff {
                Label("Starts \(kickoff.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().hour().minute()))",
                      systemImage: "clock")
                    .font(.callout.weight(.semibold))
            }
            if !current.genres.isEmpty {
                Text(current.genres.prefix(4).joined(separator: "  ·  "))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if let d = current.summary {
                // Select the summary to read all of it, like the Apple TV app.
                Button { showSummary = true } label: {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(d)
                            .font(.callout)
                            .lineLimit(4)
                            .multilineTextAlignment(.leading)
                        if d.count > 260 {
                            Text("MORE").font(.caption.weight(.bold)).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: 1050, alignment: .leading)
                    .padding(.vertical, 6)
                }
                .buttonStyle(.plain)
                .sheet(isPresented: $showSummary) {
                    TVSummarySheet(meta: current)
                }
            } else if loaded {
                Text("No summary available.")
                    .font(.callout)
                    .foregroundStyle(.tertiary)
            }
            if let entry, entry.isInContinueWatching, entry.timeOffset > 1, entry.progress > 0 {
                HStack(spacing: 16) {
                    ProgressLine(value: entry.progress).frame(width: 300)
                    Text(entry.watcherTimeLabel)
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 30) {
                Button {
                    playTitle(primaryTarget)
                } label: {
                    Label(primaryLabel, systemImage: "play.fill")
                        .padding(.horizontal, 20)
                }
                .buttonStyle(.borderedProminent)
                .tint(.white)
                .foregroundStyle(.black)
                .focused($playFocused)
                .disabled(preview.type == "series" && (!loaded || resumeVideo == nil))

            Menu {
                Button("Choose Stream") {
                    restart = false
                    target = primaryTarget
                }
                Button("Start Over") {
                    playTitle(primaryTarget, fromStart: true)
                }
                if let entry, entry.isInContinueWatching {
                    Button("Mark as Watched") { model.markFinished(entry) }
                }
            } label: { Label("More", systemImage: "ellipsis.circle").labelStyle(.iconOnly) }
            .accessibilityLabel("More playback options")
            .disabled(preview.type == "series" && (!loaded || resumeVideo == nil))

                Button {
                    model.toggleLibrary(LibrarySeed(current))
                } label: {
                    let saved = entry?.isInLibrary ?? false
                    Label(saved ? "In My List" : "My List", systemImage: saved ? "checkmark" : "plus")
                }
            }
            .padding(.top, 10)

            if !loaded {
                ProgressView().padding(.top, 10)
            } else if meta == nil {
                Label("Full details are unavailable right now.", systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 820, alignment: .bottomLeading)
        .focusSection()
    }

    // MARK: Episodes

    private var episodes: some View {
        VStack(alignment: .leading, spacing: 10) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 24) {
                    ForEach(current.seasons, id: \.self) { s in
                        Button {
                            season = s
                        } label: {
                            Text(s == 0 ? "Specials" : "Season \(s)")
                                .fontWeight(season == s ? .bold : .regular)
                        }
                        .tint(season == s ? Theme.accent : nil)
                    }
                }
                .padding(.vertical, 20)
            }
            .scrollClipDisabled()
            .focusSection()

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: TVSize.itemSpacing) {
                    let savedEpisode = current.episode(savedAs: entry?.videoId).video?.id
                    ForEach(current.sortedVideos.filter { ($0.season ?? 0) == season }) { video in
                        TVEpisodeCard(video: video,
                                      progress: savedEpisode == video.id ? entry?.progress : nil,
                                      isNext: savedEpisode == video.id) {
                            playTitle(StreamTarget(meta: current, video: video, saved: entry?.videoId))
                        }
                    }
                }
                .padding(.vertical, 36)
            }
            .scrollClipDisabled()
            .focusSection()
        }
    }

    // MARK: Play button

    /// The episode to continue: the library's current one (matched by season and episode if the addon
    /// renamed it), else the first regular episode.
    private var resumeVideo: Video? {
        guard current.hasEpisodes else { return nil }
        if let v = current.episode(savedAs: entry?.videoId).video { return v }
        return current.sortedVideos.first { ($0.season ?? 0) > 0 } ?? current.sortedVideos.first
    }

    private var primaryTarget: StreamTarget {
        StreamTarget(meta: current, video: resumeVideo, saved: entry?.videoId)
    }

    /// A game's start time while it's still ahead.
    private var kickoff: Date? {
        guard let event = current.event ?? preview.event, !event.live,
              let start = event.kickoff, start > Date() else { return nil }
        return start
    }

    private var primaryLabel: String {
        if (current.event ?? preview.event)?.live == true { return "Watch Live" }
        // Resume only when Play really starts from the saved point (setting on, not past the credits).
        let resumes = resumeOn && model.startPosition(for: primaryTarget) > 0
        if let v = resumeVideo { return "\(resumes ? "Resume" : "Play") \(v.episodeLabel)" }
        return resumes ? "Resume" : "Play"
    }

    // MARK: Loading

    private func load() async {
        // A game that hasn't started opens its details with the start time instead of playing.
        if preview.startsLater { didAutoplay = true }
        if !didAutoplay, let requested = autoplayVideoId, preview.type == "movie" || preview.isLive {
            didAutoplay = true
            var movie = current
            if requested != movie.id {
                movie.defaultVideoId = requested
            } else if movie.defaultVideoId == nil, let entry, entry.isInContinueWatching {
                movie.defaultVideoId = entry.videoId
            }
            playTitle(StreamTarget(meta: movie, video: nil), fromStart: startAtBeginning)
        }
        if meta == nil {
            meta = await AddonClient.meta(addons: model.addons, type: preview.type, id: preview.id)
            if let meta { TitleDetails.shared.remember(meta) }
            loaded = true
            if let v = resumeVideo { season = v.season ?? 1 }
            else if let first = current.seasons.first { season = first }
        }
        if !Task.isCancelled, !didAutoplay, let vid = autoplayVideoId {
            didAutoplay = true
            let saved = current.episode(savedAs: vid)
            if let video = saved.video {
                playTitle(StreamTarget(meta: current, video: video, saved: vid), fromStart: startAtBeginning)
            } else if saved.ambiguous {
                // Several episodes share the saved number: open that season so the person picks.
                if let number = MetaItem.seasonEpisode(vid) { season = number.season }
            } else if current.hasEpisodes, vid == "first", let first = resumeVideo {
                playTitle(StreamTarget(meta: current, video: first), fromStart: startAtBeginning)
            } else if !current.hasEpisodes && current.type != "series" {
                playTitle(StreamTarget(meta: current, video: nil), fromStart: startAtBeginning)
            }
        }
    }
}

/// One episode: a 16:9 still with the episode's title and date under it.
struct TVEpisodeCard: View {
    let video: Video
    let progress: Double?
    let isNext: Bool
    let action: () -> Void

    private static let dateFormat: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        return f
    }()

    private let width: CGFloat = 400

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button(action: action) {
                Color.clear
                    .frame(width: width, height: width * 9 / 16)
                    .overlay { RemoteImage(url: video.thumbnail, placeholderText: video.episodeLabel) }
                    .overlay(alignment: .bottom) {
                        if let progress, progress > 0 { ProgressLine(value: progress).padding(12) }
                    }
                    .overlay(alignment: .topLeading) {
                        if isNext {
                            Text("Up Next")
                                .font(.caption2.weight(.bold))
                                .padding(.horizontal, 10).padding(.vertical, 4)
                                .background(Theme.accent, in: Capsule())
                                .padding(12)
                        }
                    }
            }
            .buttonStyle(.card)

            VStack(alignment: .leading, spacing: 4) {
                Text(titleLine)
                    .font(.caption.weight(.semibold))
                    .lineLimit(2)
                if let date = video.releasedDate {
                    Text(video.isUpcoming ? "Coming \(Self.dateFormat.string(from: date))" : Self.dateFormat.string(from: date))
                        .font(.caption2)
                        .foregroundStyle(video.isUpcoming ? Theme.accent : .secondary)
                }
                if let overview = video.overview, !overview.isEmpty {
                    Text(overview)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                }
            }
            .frame(width: width, alignment: .leading)
        }
        .opacity(video.isUpcoming ? 0.6 : 1)
    }

    private var titleLine: String {
        if let e = video.episode { return video.title.isEmpty ? "Episode \(e)" : "\(e). \(video.title)" }
        return video.title
    }
}

/// The whole summary, opened from a title's page.
struct TVSummarySheet: View {
    let meta: MetaItem

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                Text(meta.name)
                    .font(.title2.weight(.bold))
                let line = TVText.metaLine(meta)
                if !line.isEmpty {
                    Text(line).font(.callout.weight(.medium)).foregroundStyle(.secondary)
                }
                if let summary = meta.summary {
                    Text(summary).font(.body)
                }
                if !meta.directors.isEmpty {
                    Text("Directed by \(meta.directors.prefix(3).joined(separator: ", "))")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if !meta.cast.isEmpty {
                    Text("Starring \(meta.cast.prefix(5).joined(separator: ", "))")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: 1200, alignment: .leading)
            .padding(60)
            .focusable()
        }
    }
}
