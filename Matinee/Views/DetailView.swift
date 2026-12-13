import SwiftUI

struct DetailView: View {
    let preview: MetaItem
    let autoplayVideoId: String?
    var startAtBeginning = false

    @Environment(AppModel.self) private var model
    @Environment(\.sizing) private var sizing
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
    @State private var showFullDescription = false
    @State private var similar: [MetaItem] = []
    @State private var people: [Person] = []

    private var current: MetaItem { meta ?? TitleDetails.shared.enriched(preview) }
    private var entry: LibraryEntry? { model.entry(for: preview.id) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                header
                if sizing.regular && current.hasEpisodes {
                    HStack(alignment: .top, spacing: 32) {
                        info.frame(width: 380, alignment: .leading)
                        episodes.frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.horizontal, sizing.hPad)
                } else {
                    VStack(alignment: .leading, spacing: 28) {
                        info
                        if current.hasEpisodes { episodes }
                    }
                    .frame(maxWidth: 820, alignment: .leading)
                    .padding(.horizontal, sizing.hPad)
                }
                if !people.isEmpty {
                    CastRow(people: people).padding(.top, 36)
                }
                if !similar.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        RowHeader(title: "More Like This").padding(.horizontal, sizing.hPad)
                        PosterRow(items: similar)
                    }
                    .padding(.top, 36)
                }
            }
            .padding(.bottom, 40)
        }
        .background(Theme.background)
        .ignoresSafeArea(edges: .top)
        .toolbarBackground(.hidden, for: .navigationBar)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $target) { t in
            StreamPickerView(target: t, restart: restart)
                .presentationDetents([.large, .medium])
                .presentationDragIndicator(.visible)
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
    }

    // MARK: Header

    private var header: some View {
        // Let large text grow the header. Artwork never determines the page width.
        VStack(alignment: .leading, spacing: 12) {
            Spacer(minLength: sizing.regular ? 210 : 144)
            WatcherTitle(meta: current, size: sizing.regular ? 44 : 32,
                         logoHeight: sizing.regular ? 108 : 76)
                .frame(maxWidth: sizing.regular ? 420 : 300, alignment: .leading)
            metaLine
            if let kickoff {
                Label("Starts \(kickoff.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().hour().minute()))",
                      systemImage: "clock")
                    .font(.subheadline.weight(.semibold))
            }
            actionButtons
        }
        .padding(.horizontal, sizing.hPad)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity, minHeight: sizing.regular ? 430 : 334, alignment: .bottomLeading)
        .background { WatcherBackdrop(meta: current) }
    }

    private var metaLine: some View {
        HStack(spacing: 10) {
            if let year = current.year { Text(year) }
            if let runtime = current.runtime, !runtime.isEmpty { Text(runtime) }
            if let rating = current.imdbRating, !rating.isEmpty {
                Label(rating, systemImage: "star.fill").labelStyle(.titleAndIcon)
            }
            if current.hasEpisodes {
                let count = current.seasons.filter { $0 > 0 }.count
                if count > 0 { Text(count == 1 ? "1 Season" : "\(count) Seasons") }
            }
        }
        .font(.subheadline.weight(.medium))
        .foregroundStyle(.secondary)
    }

    private var actionButtons: some View {
        HStack(spacing: 12) {
            Button {
                playTitle(primaryTarget)
            } label: {
                Label(primaryLabel, systemImage: "play.fill")
                    .font(.headline)
                    .frame(maxWidth: sizing.regular ? 260 : .infinity)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .tint(.white)
            .foregroundStyle(.black)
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
            } label: { Image(systemName: "ellipsis").watcherGlass() }
            .buttonStyle(.plain)
            .accessibilityLabel("More playback options")
            .disabled(preview.type == "series" && (!loaded || resumeVideo == nil))

            Button {
                model.toggleLibrary(LibrarySeed(current))
            } label: {
                Image(systemName: (entry?.isInLibrary ?? false) ? "checkmark" : "plus")
                    .font(.headline)
                    .watcherGlass()
            }
            .buttonStyle(.plain)
            .sensoryFeedback(.selection, trigger: entry?.isInLibrary == true)
            .accessibilityLabel((entry?.isInLibrary ?? false) ? "Remove from My List" : "Add to My List")
        }
        .controlSize(.large)
        .padding(.top, 4)
    }

    // MARK: Info

    private var info: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !current.genres.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(current.genres, id: \.self) { Chip(text: $0) }
                    }
                }
            }
            if let d = current.summary {
                VStack(alignment: .leading, spacing: 6) {
                    Text(d)
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .lineLimit(showFullDescription ? nil : 4)
                        .onTapGesture { withAnimation { showFullDescription.toggle() } }
                    if d.count > 180 {
                        Button(showFullDescription ? "Less" : "More") {
                            withAnimation { showFullDescription.toggle() }
                        }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    }
                }
            } else if loaded {
                Text("No summary available.")
                    .font(.body)
                    .foregroundStyle(.tertiary)
            }
            if let entry, entry.isInContinueWatching, entry.timeOffset > 1, entry.progress > 0 {
                VStack(alignment: .leading, spacing: 6) {
                    ProgressLine(value: entry.progress)
                    Text(entry.watcherTimeLabel)
                        .font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: 360)
            }
            if !loaded {
                ProgressView().padding(.top, 8)
            } else if meta == nil {
                Label("Full details are unavailable right now.", systemImage: "exclamationmark.triangle")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(.top, 8)
    }

    // MARK: Episodes

    private var episodes: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Episodes").font(.title2.bold()).accessibilityAddTraits(.isHeader)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(current.seasons, id: \.self) { s in
                        Button {
                            withAnimation(.snappy) { season = s }
                        } label: {
                            Text(s == 0 ? "Specials" : "Season \(s)")
                                .font(.subheadline.weight(.semibold))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .foregroundStyle(season == s ? Theme.onAccent : Color.primary)
                                .background(season == s ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.white.opacity(0.1)),
                                            in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .scrollClipDisabled()

            LazyVStack(alignment: .leading, spacing: 16) {
                let savedEpisode = current.episode(savedAs: entry?.videoId).video?.id
                ForEach(current.sortedVideos.filter { ($0.season ?? 0) == season }) { video in
                    Button {
                        playTitle(StreamTarget(meta: current, video: video, saved: entry?.videoId))
                    } label: {
                        EpisodeRow(video: video,
                                   progress: savedEpisode == video.id ? entry?.progress : nil,
                                   regular: sizing.regular)
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button {
                            playTitle(StreamTarget(meta: current, video: video, saved: entry?.videoId))
                        } label: {
                            Label(video.isUpcoming ? "Find Streams" : "Play", systemImage: "play.fill")
                        }
                    } preview: {
                        EpisodePreview(video: video)
                    }
                }
            }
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
            let base = preview.id
            meta = await AddonClient.meta(addons: model.addons, type: preview.type, id: base)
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

struct EpisodeRow: View {
    let video: Video
    let progress: Double?
    let regular: Bool

    private static let dateFormat: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        return f
    }()

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            ZStack(alignment: .bottom) {
                RemoteImage(url: video.thumbnail, placeholderText: video.episodeLabel)
                    .frame(width: regular ? 210 : 136, height: (regular ? 210 : 136) * 9 / 16)
                    .clipped()
                if let progress, progress > 0 {
                    ProgressLine(value: progress).padding(6)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay {
                Image(systemName: "play.fill")
                    .font(.caption)
                    .padding(8)
                    .background(.ultraThinMaterial, in: Circle())
                    .opacity(video.isUpcoming ? 0 : 1)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(titleLine)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
                if let date = video.releasedDate {
                    Text(video.isUpcoming ? "Coming \(Self.dateFormat.string(from: date))" : Self.dateFormat.string(from: date))
                        .font(.caption)
                        .foregroundStyle(video.isUpcoming ? Theme.accent : .secondary)
                }
                if let overview = video.overview, !overview.isEmpty {
                    Text(overview)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(regular ? 4 : 3)
                }
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .opacity(video.isUpcoming ? 0.6 : 1)
    }

    private var titleLine: String {
        if let e = video.episode { return video.title.isEmpty ? "Episode \(e)" : "\(e). \(video.title)" }
        return video.title
    }
}

/// Press and hold an episode for its full summary.
struct EpisodePreview: View {
    let video: Video

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if video.thumbnail != nil {
                RemoteImage(url: video.thumbnail)
                    .frame(width: 320, height: 180)
                    .clipped()
            }
            VStack(alignment: .leading, spacing: 8) {
                Text(video.episodeLabel)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(video.title.isEmpty ? video.episodeLabel : video.title)
                    .font(.headline)
                    .lineLimit(2)
                if let overview = video.overview?.trimmingCharacters(in: .whitespacesAndNewlines), !overview.isEmpty {
                    Text(overview)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("No summary available.")
                        .font(.subheadline)
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(14)
        }
        .frame(width: 320, alignment: .leading)
        .background(Theme.background)
    }
}
