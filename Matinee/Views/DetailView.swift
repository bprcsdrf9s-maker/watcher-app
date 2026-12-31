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

    @State private var detailsGeneration: UUID?
    @State private var loaded = false
    @State private var season = 1
    /// "4K", "Dolby Vision", "Dolby Atmos": read from the file Play would choose.
    @State private var badges: [String] = []
    /// The cuts Play could use ("Theatrical", "Unrated"), when the streams come in more than one.
    @State private var editions: [Edition] = []
    @State private var target: StreamTarget?
    @State private var quick: StreamTarget?
    @State private var restart = false
    /// The trailer playing muted behind the header.
    @State private var trailer = TrailerState()
    @State private var headerVisible = true
    @Environment(\.scenePhase) private var phase
    private func playTitle(_ choice: StreamTarget, fromStart: Bool = false) {
        // The schedule is checked again right before anything is looked up: a game never plays early.
        guard kickoff == nil, !choice.meta.startsLater else { return }
        // Whatever starts now replaces an Instant Play that was waiting on Check Again.
        waitingForSchedule = false
        // Downloaded: plays from the device straight away, with or without internet.
        if let local = Downloads.shared.matching(choice, profile: model.activeProfileId) {
            Downloads.shared.play(local, model: model, restart: fromStart, target: choice)
            return
        }
        // A Watcher account with nothing to stream from: set that up instead of an empty stream list.
        if model.offerStreamSetupIfNeeded() { return }
        Haptics.play()
        restart = fromStart
        if Pref.manual || choice.video?.isUpcoming == true { target = choice }
        else { quick = choice }
    }

    /// Opens the stream list, unless it's a game that hasn't started.
    private func chooseStream(_ choice: StreamTarget) {
        guard kickoff == nil, !choice.meta.startsLater else { return }
        waitingForSchedule = false
        restart = false
        target = choice
    }

    /// What a pick from "Which episode?" does.
    private enum EpisodeAction { case play, startOver, chooseStream }
    @State private var episodeAction: EpisodeAction?
    @State private var episodeChoices: [Video] = []
    /// Bumped when a game's start time arrives, so the page switches from "Starts at" to Play.
    @State private var clock = Date()
    /// Instant Play was asked for, but the game's status or time wasn't clear: Check Again can still start it.
    @State private var waitingForSchedule = false
    @State private var checkingSchedule = false
    /// Try Again after the details (and so a series' episode list) couldn't be loaded.
    @State private var retrying = false

    private func askWhichEpisode(_ videos: [Video], then action: EpisodeAction) {
        episodeChoices = videos
        episodeAction = action
    }

    private func run(_ action: EpisodeAction, _ choice: StreamTarget) {
        switch action {
        case .play: playTitle(choice)
        case .startOver: playTitle(choice, fromStart: true)
        case .chooseStream: chooseStream(choice)
        }
    }

    /// Play, Start Over and Choose Stream: when several episodes match where the person left off,
    /// nothing starts until they pick one.
    private func perform(_ action: EpisodeAction) {
        if unclearEpisodes.isEmpty { run(action, primaryTarget) }
        else { askWhichEpisode(unclearEpisodes, then: action) }
    }

    /// An episode from the list or the chooser. One of several matches for the saved episode still
    /// resumes from the saved time once the person has picked it.
    private func episodeTarget(_ video: Video) -> StreamTarget {
        var choice = StreamTarget(meta: current, video: video, saved: entry?.videoId)
        if choice.savedVideoId == nil, video.id != entry?.videoId,
           current.episodeMatches(savedAs: entry?.videoId).contains(where: { $0.id == video.id }) {
            choice.savedVideoId = entry?.videoId
        }
        return choice
    }

    @State private var didAutoplay = false
    @State private var showFullDescription = false
    /// The story's height as shown and in full, so More is there exactly when some of it is hidden.
    @State private var storyHeight: CGFloat = 0
    @State private var fullStoryHeight: CGFloat = 0
    @State private var similar: [MetaItem] = []
    @State private var people: [Person] = []
    /// The cast was looked up. (Until then it's the names the addon sent, and asked for again.)
    @State private var castAnswered = false
    /// The page's width, so the episode layout can fit narrower iPads, Split View and larger text.
    @State private var pageWidth: CGFloat = 0
    @Environment(\.dynamicTypeSize) private var typeSize

    /// The story beside the episodes only when both have room (a wide iPad window at normal text sizes).
    /// Narrower iPads (768 and 820 pt), Split View and larger text put the episodes under the header at
    /// full width, so episode titles never get squeezed.
    private var sideBySide: Bool {
        sizing.regular && current.hasEpisodes && pageWidth >= 1000 && typeSize <= .xLarge
    }

    /// The width the episode list gets in the current layout.
    private var episodesWidth: CGFloat {
        let content = max(0, pageWidth - sizing.hPad * 2)
        return sideBySide ? content - 380 - 32 : min(820, content)
    }

    /// Episode artwork: 210 pt on iPad and 132 on iPhone, but never more than about a third of the row,
    /// so the title, date and play button keep their room.
    private var thumbWidth: CGFloat {
        let base: CGFloat = sizing.regular ? 210 : 132
        guard pageWidth > 0 else { return base }
        return max(96, min(base, (episodesWidth * 0.36).rounded()))
    }

    private var current: MetaItem {
        guard var details = meta else { return TitleDetails.shared.enriched(preview) }
        if !preview.alternateVideoIds.isEmpty { details.includeFiles(from: preview) }
        return details.named(like: preview).officiallyNamed
    }
    private var entry: LibraryEntry? { model.entry(for: preview.id) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                header
                if sideBySide {
                    HStack(alignment: .top, spacing: 32) {
                        info.frame(width: 380, alignment: .leading)
                        episodes.frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.horizontal, sizing.hPad)
                } else {
                    // Episodes first, then the story, like the streaming apps.
                    VStack(alignment: .leading, spacing: 24) {
                        if current.hasEpisodes { episodes }
                        info
                    }
                    .frame(maxWidth: 820, alignment: .leading)
                    .padding(.horizontal, sizing.hPad)
                }
                if !similar.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        RowHeader(title: "More Like This").padding(.horizontal, sizing.hPad)
                        PosterRow(items: similar)
                    }
                    .padding(.top, 32)
                }
                if !people.isEmpty {
                    CastRow(people: people).padding(.top, 32)
                }
            }
            .padding(.bottom, 40)
        }
        .background { pageColor.animation(.easeInOut(duration: 0.6), value: pageColor) }
        .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { pageWidth = $0 }
        .ignoresSafeArea(edges: .top)
        .toolbarBackground(.hidden, for: .navigationBar)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $target) { t in
            StreamPickerView(target: t, restart: restart)
                .presentationDetents([.large, .medium])
                .presentationDragIndicator(.visible)
        }
        .confirmationDialog("Which episode?", isPresented: Binding(
            get: { episodeAction != nil }, set: { if !$0 { episodeAction = nil } }
        ), titleVisibility: .visible, presenting: episodeAction) { action in
            ForEach(episodeChoices) { video in
                Button(video.title.isEmpty ? video.episodeLabel : "\(video.episodeLabel) · \(video.title)") {
                    run(action, episodeTarget(video))
                }
            }
        } message: { _ in
            Text("More than one episode matches where you left off. Pick the one you were watching.")
        }
        .task(id: kickoff) {
            // When a game's start time arrives, swap "Starts at" for Play.
            guard let kickoff else { return }
            do { try await Task.sleep(for: .seconds(max(1, kickoff.timeIntervalSinceNow + 1))) } catch { return }
            clock = Date()
        }
        .overlay {
            if let choice = quick {
                QuickLaunch(target: choice, restart: restart, cancel: { quick = nil }, choose: {
                    quick = nil
                    target = choice
                }).id(choice.id)
            }
        }
        .task(id: TitleDetails.shared.generation) {
            // Start over only when the profile or its providers changed, not every time the page reappears.
            let generation = TitleDetails.shared.generation
            if let seen = detailsGeneration, seen != generation {
                meta = nil
                loaded = false
            }
            detailsGeneration = generation
            await load()
        }
        .task(id: tintSource) { await ArtworkTint.shared.load(tintSource) }
        .task(id: current.id) { await ContentRatings.shared.load(current) }
        .task(id: trailerKey) {
            guard trailerKey != nil else { trailer.reset(); return }
            await trailer.start(for: current, after: 3)
        }
        .task(id: loaded) {
            guard loaded, similar.isEmpty else { return }
            let known = Set(model.library.filter { $0.isWatched || $0.isInLibrary }.map(\.id))
                .union(NotInterested.ids(profile: model.activeProfileId))
            similar = await TasteRecommender.similar(to: current, known: known)
        }
        .task(id: loaded) {
            guard loaded, !castAnswered else { return }
            await untilAnswered {
                let (found, answered) = await People.shared.castAndCrew(for: current)
                if !found.isEmpty { people = found }
                castAnswered = answered
                return answered
            }
        }
    }

    // MARK: Header

    private var header: some View {
        // Let large text grow the header. Artwork never determines the page width. On iPhone everything
        // is centered under the artwork; iPad keeps it to the left.
        let centered = !sizing.regular
        return VStack(alignment: centered ? .center : .leading, spacing: 12) {
            Spacer(minLength: sizing.regular ? 230 : 250)
            WatcherTitle(meta: current, size: sizing.regular ? 44 : 34,
                         logoHeight: sizing.regular ? 108 : 80, centered: centered)
                .frame(maxWidth: sizing.regular ? 420 : 300, alignment: centered ? .center : .leading)
            metaLine
            if !badges.isEmpty { QualityBadges(badges: badges) }
            if editions.count > 1 { editionMenu }
            if let cut = savedEdition {
                Label("Downloaded · \(cut.label)", systemImage: "arrow.down.circle.fill")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if let kickoff {
                Label("Starts \(kickoff.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().hour().minute()))",
                      systemImage: "clock")
                    .font(.subheadline.weight(.semibold))
            }
            scheduleNote
            actionButtons
            progress
        }
        .multilineTextAlignment(centered ? .center : .leading)
        .padding(.horizontal, sizing.hPad)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity, minHeight: sizing.regular ? 450 : 430, alignment: centered ? .bottom : .bottomLeading)
        .background {
            WatcherBackdrop(meta: current, base: pageColor, trailer: AnyView(TrailerLayer(state: trailer)))
        }
        .overlay(alignment: .topTrailing) {
            TrailerMuteButton(state: trailer)
                .padding(.top, sizing.regular ? 120 : 104)
                .padding(.trailing, sizing.hPad)
        }
        .animation(.easeOut(duration: 0.25), value: badges)
        .animation(.easeOut(duration: 0.25), value: editions)
        .animation(.easeInOut(duration: 0.3), value: trailer.showing)
        .onScrollVisibilityChange(threshold: 0.35) { headerVisible = $0 }
        .task(id: badgeKey) { await loadBadges() }
        .task(id: editionKey) { await loadEditions() }
    }

    private var savedEdition: Edition? {
        guard let file = Downloads.shared.completed(forVideo: primaryTarget.videoId, profile: model.activeProfileId),
              file.metaId == current.id, file.type == current.type else { return nil }
        return file.edition
    }

    /// "Version: Theatrical ▾": which cut Play starts. Saved for the title (a show's covers its episodes).
    private var editionMenu: some View {
        let chosen = Downloads.shared.matching(primaryTarget, profile: model.activeProfileId)?.edition
            ?? EditionChoice.shared.current(for: current.id, available: editions) ?? .theatrical
        return Menu {
            Picker("Version", selection: Binding(get: { chosen },
                                                 set: { EditionChoice.shared.pick($0, for: current.id) })) {
                ForEach(editions) { Text($0.label).tag($0) }
            }
        } label: {
            HStack(spacing: 4) {
                Text("Version: \(chosen.label)")
                Image(systemName: "chevron.down").font(.caption2.weight(.bold))
            }
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.white.opacity(0.16), in: Capsule())
        }
        .accessibilityLabel("Version, \(chosen.label)")
    }

    /// Reads which cuts the streams come in. Uses the same lookup Play starts from, so it also gets Play ready.
    /// The video Play would start, without the version picked: changing the version keeps the menu.
    private var editionKey: String? {
        guard badgeKey != nil, !model.addons.isEmpty else { return nil }
        let providers = model.addons.map(\.transportUrl).joined(separator: ",")
        return primaryTarget.videoId + "|" + providers + "|" + (savedEdition?.rawValue ?? "")
    }

    private func loadEditions() async {
        editions = []
        guard editionKey != nil else { return }
        try? await Task.sleep(for: .milliseconds(900))
        guard !Task.isCancelled else { return }
        let target = primaryTarget
        let streams = StreamPrefetch.shared.model(for: target, addons: model.addons)
        await streams.load(addons: model.addons, for: target)
        guard !Task.isCancelled else { return }
        editions = streams.editions
        if let savedEdition, !editions.contains(savedEdition) { editions.append(savedEdition) }
    }

    /// The artwork the page takes its color from.
    private var tintSource: URL? { current.backdrop ?? current.poster }
    /// The page's background: a deep version of the artwork's color once it's known.
    private var pageColor: Color { ArtworkTint.shared.tint(for: tintSource) ?? Theme.background }

    /// The trailer plays only while the page is on screen with nothing over it.
    private var trailerKey: String? {
        guard loaded, quick == nil, target == nil, headerVisible, phase == .active,
              !PlaybackActivity.shared.playing, !current.isLive, !current.isSportsEvent else { return nil }
        return current.id
    }

    /// The video Play would start, once the page knows it (a movie, or the episode to continue).
    private var badgeKey: String? {
        guard loaded, !current.isLive, !current.isSportsEvent, kickoff == nil,
              !current.hasEpisodes || resumeVideo != nil else { return nil }
        if let file = Downloads.shared.matching(primaryTarget, profile: model.activeProfileId) {
            return "local:" + file.id + "|" + BestStream.audioLanguages
        }
        guard !current.missingEpisodes, !model.addons.isEmpty else { return nil }
        return TitleQuality.shared.key(primaryTarget, addons: model.addons)
    }

    private func loadBadges() async {
        guard let requestedKey = badgeKey else { badges = []; return }
        badges = []
        if let local = Downloads.shared.matching(primaryTarget, profile: model.activeProfileId) {
            let url = DownloadFiles.url(local.fileName)
            let result = await Task.detached(priority: .utility) {
                StreamProber.probe(url: url, headers: [:], timeout: 3)
            }.value
            guard !Task.isCancelled, badgeKey == requestedKey, let file = result.file, file.video != nil else { return }
            badges = file.badges(description: "", hardwareAV1: BestStream.hardwareAV1, languages: BestStream.audioLanguages)
            return
        }
        if let hit = TitleQuality.shared.remembered(for: primaryTarget, addons: model.addons) {
            badges = hit
            return
        }
        // After the page itself has settled.
        try? await Task.sleep(for: .milliseconds(600))
        guard !Task.isCancelled else { return }
        let found = await TitleQuality.shared.badges(for: primaryTarget, addons: model.addons)
        guard !Task.isCancelled else { return }
        badges = found
    }

    /// "PG-13  2026 • Adventure • 1 Season".
    private var metaLine: some View {
        HStack(spacing: 8) {
            if let rating = ContentRatings.shared.rating(for: current) { RatingBadge(rating: rating) }
            metaText
        }
    }

    private var metaText: some View {
        var parts: [String] = []
        if let year = current.year { parts.append(year) }
        if let genre = current.genres.first { parts.append(genre) }
        if let runtime = current.runtime, !runtime.isEmpty, !current.hasEpisodes { parts.append(runtime) }
        if current.hasEpisodes {
            let count = current.seasons.filter { $0 > 0 }.count
            if count > 0 { parts.append(count == 1 ? "1 Season" : "\(count) Seasons") }
        }
        if let rating = current.imdbRating, !rating.isEmpty { parts.append("★ \(rating)") }
        return Text(parts.joined(separator: "  •  "))
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.white.opacity(0.85))
            .lineLimit(1).minimumScaleFactor(0.8)
    }

    /// How far into the movie or episode, right under the buttons.
    @ViewBuilder private var progress: some View {
        if let entry, entry.isInContinueWatching, entry.timeOffset > 1, entry.progress > 0 {
            HStack(spacing: 12) {
                ProgressLine(value: entry.progress)
                Text(entry.watcherTimeLabel)
                    .font(.footnote).foregroundStyle(.secondary).fixedSize()
            }
            .frame(maxWidth: sizing.regular ? 420 : .infinity)
            .padding(.top, 4)
        }
    }

    private var actionButtons: some View {
        HStack(spacing: 12) {
            Button {
                perform(.play)
            } label: {
                Label(primaryLabel, systemImage: kickoff == nil ? "play.fill" : "clock")
                    .font(.headline)
                    .frame(maxWidth: sizing.regular ? 260 : .infinity)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .tint(.white)
            .foregroundStyle(.black)
            .disabled(playDisabled)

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

            Menu {
                Button("Choose Stream") { perform(.chooseStream) }
                Button("Start Over") { perform(.startOver) }
                if let entry, entry.isInContinueWatching {
                    Button("Mark as Watched") { model.markFinished(entry) }
                }
                if canDownload(primaryTarget) {
                    downloadButton(for: primaryTarget, label: current.hasEpisodes ? "Download Episode" : "Download")
                }
            } label: { Image(systemName: "ellipsis").watcherGlass() }
            .buttonStyle(.plain)
            .accessibilityLabel("More playback options")
            .disabled(playDisabled)
        }
        .controlSize(.large)
        .padding(.top, 4)
    }

    // MARK: Info

    private var info: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let d = current.summary {
                VStack(alignment: .leading, spacing: 6) {
                    Text(d)
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .lineLimit(showFullDescription ? nil : 4)
                        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { storyHeight = $0 }
                        .background(alignment: .top) {
                            Text(d).font(.body).fixedSize(horizontal: false, vertical: true).hidden()
                                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { fullStoryHeight = $0 }
                        }
                        .onTapGesture { withAnimation { showFullDescription.toggle() } }
                    if showFullDescription || fullStoryHeight > storyHeight + 1 {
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
            if !loaded {
                ProgressView().padding(.top, 8)
            } else if needsRetry {
                // Nothing loaded (often the episode list too): say so and offer another try.
                HStack(spacing: 14) {
                    Label(current.missingEpisodes ? "Episodes are unavailable right now." : "Full details are unavailable right now.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                    Button(retrying ? "Loading…" : "Try Again") {
                        Task { await retryDetails() }
                    }
                    .disabled(retrying)
                }
                .font(.footnote)
            }
        }
        .padding(.top, 8)
    }

    // MARK: Episodes

    private var episodes: some View {
        VStack(alignment: .leading, spacing: 14) {
            // "Season 1 ⌄": a menu when there's more than one group. The menu, the header and the list all
            // use the same groups, so every episode shows up exactly once.
            let shown = current.shownSeason(season)
            if current.seasons.count > 1 {
                Menu {
                    Picker("Season", selection: Binding(get: { shown }, set: { s in
                        Haptics.select()
                        withAnimation(.snappy) { season = s }
                    })) {
                        ForEach(current.seasons, id: \.self) { Text(current.seasonName($0)).tag($0) }
                    }
                } label: {
                    HStack(spacing: 8) {
                        Text(current.seasonName(shown)).font(.watcher(.title3))
                        Image(systemName: "chevron.down").font(.subheadline.weight(.semibold))
                    }
                    .foregroundStyle(.white)
                }
                .accessibilityLabel("Season, \(current.seasonName(shown))")
            } else {
                Text(current.seasonName(shown)).font(.watcher(.title3)).accessibilityAddTraits(.isHeader)
            }

            LazyVStack(alignment: .leading, spacing: 16) {
                let savedEpisode = current.episode(savedAs: entry?.videoId).video?.id
                ForEach(current.videos(inSeason: shown)) { video in
                    Button {
                        playTitle(episodeTarget(video))
                    } label: {
                        EpisodeRow(video: video,
                                   progress: savedEpisode == video.id ? entry?.progress : nil,
                                   regular: sizing.regular, thumbWidth: thumbWidth,
                                   download: Downloads.shared.item(forVideo: video.id, profile: model.activeProfileId))
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button {
                            playTitle(episodeTarget(video))
                        } label: {
                            Label(video.isUpcoming ? "Find Streams" : "Play", systemImage: "play.fill")
                        }
                        if canDownload(episodeTarget(video)) {
                            downloadButton(for: episodeTarget(video), label: "Download Episode")
                        }
                    } preview: {
                        EpisodePreview(video: video)
                    }
                }
            }
        }
    }

    // MARK: Downloads

    private func canDownload(_ choice: StreamTarget) -> Bool {
        !current.isLive && !current.isSportsEvent && choice.video?.isUpcoming != true
            && (current.type == "movie" || choice.video != nil)
    }

    /// Download, or Remove Download once it's on the device (or on its way).
    @ViewBuilder
    private func downloadButton(for choice: StreamTarget, label: String) -> some View {
        if let existing = Downloads.shared.item(forVideo: choice.videoId, profile: model.activeProfileId), existing.state != .failed {
            Button(role: .destructive) { Downloads.shared.remove(existing) } label: {
                Label(existing.state == .done ? "Remove Download" : "Cancel Download", systemImage: "trash")
            }
        } else {
            Button {
                Task { await Downloads.shared.download(choice, model: model) }
            } label: { Label(label, systemImage: "arrow.down.circle") }
        }
    }

    // MARK: Play button

    /// The episode to continue: the library's current one (matched by season and episode if the addon
    /// renamed it), else the first regular episode. Nil while several episodes match the saved one.
    private var resumeVideo: Video? { current.continueEpisode(entry: entry) }

    /// Several episodes match the saved one (the addon renamed them and they share a number).
    private var unclearEpisodes: [Video] {
        guard current.hasEpisodes else { return [] }
        let matches = current.episodeMatches(savedAs: entry?.videoId)
        return matches.count > 1 ? matches : []
    }

    private var primaryTarget: StreamTarget {
        StreamTarget(meta: current, video: resumeVideo, saved: entry?.videoId)
    }

    /// The game's status. Once the details arrive it's the answer as merged at that moment (the card, or the
    /// last status on Check Again, filling in what it left out), never judged again against the old card:
    /// a game rescheduled to a later time stays rescheduled when that time comes.
    private var event: WatcherEvent? {
        if let meta { return meta.event }
        return WatcherEvent.merged(current.event, preview.event)
    }

    /// A game's start time while it's still ahead.
    private var kickoff: Date? {
        _ = clock
        // The shared rule: a postponed or canceled game shows that status (and Check Again) right away, not its
        // old time; a normal "not live yet" game keeps its countdown.
        guard let event, event.startsLater else { return nil }
        return event.kickoff
    }

    /// A game whose status or time isn't clear (or that the provider says is off): say so, and offer
    /// Check Again. Play still works by hand. Ordinary channels never show this.
    @ViewBuilder private var scheduleNote: some View {
        if preview.isSportsEvent, loaded, kickoff == nil, !(event?.readyToPlay ?? false) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 14) {
                    if let status = event?.offStatus {
                        Label(status, systemImage: "calendar.badge.exclamationmark")
                    } else if event?.kickoff != nil {
                        // Past its start time, but the provider doesn't say it's live yet.
                        Label("Not live yet", systemImage: "clock.badge.questionmark")
                    } else {
                        Label("Start time not listed", systemImage: "questionmark.circle")
                    }
                    Button(checkingSchedule ? "Checking…" : "Check Again") {
                        Task { await refreshSchedule() }
                    }
                    .disabled(checkingSchedule)
                }
                // The old start time, for reference only.
                if event?.off == true, let old = event?.kickoff {
                    Text("Was set for \(old.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().hour().minute()))")
                        .foregroundStyle(.secondary)
                }
            }
            .font(.subheadline.weight(.semibold))
        }
    }

    private var needsRetry: Bool { meta == nil || current.missingEpisodes }

    /// Retain the summary if another attempt has no episode list.
    private func retryDetails() async {
        guard needsRetry, !retrying else { return }
        retrying = true
        defer { retrying = false }
        let generation = TitleDetails.shared.generation
        var found = await AddonClient.meta(addons: model.addons, type: preview.type, id: preview.id)
        guard !Task.isCancelled, generation == TitleDetails.shared.generation else { return }
        guard !Task.isCancelled, found != nil, needsRetry else { return }
        if preview.type == "series" { found = found?.filling(from: current) }
        let merged = WatcherEvent.merged(found?.event, meta?.event ?? preview.event)
        found?.event = merged
        meta = found
        if let meta { TitleDetails.shared.remember(meta) }
        season = current.openingSeason(resume: resumeVideo, unclear: unclearEpisodes)
    }

    /// Asks for the game's details again (Check Again). If Instant Play was waiting on them and the game
    /// is now confirmed, it starts.
    private func refreshSchedule() async {
        guard !checkingSchedule else { return }
        checkingSchedule = true
        defer { checkingSchedule = false }
        // The last known status (not the original card) fills in what this answer leaves out.
        let known = event
        let generation = TitleDetails.shared.generation
        var found = await AddonClient.meta(addons: model.addons, type: preview.type, id: preview.id)
        guard !Task.isCancelled, generation == TitleDetails.shared.generation else { return }
        guard !Task.isCancelled, found != nil else { return }
        let merged = WatcherEvent.merged(found?.event, known)
        found?.event = merged
        meta = found
        if let meta { TitleDetails.shared.remember(meta) }
        // The status always updates; playback only if Instant Play is still waiting and the viewer hasn't
        // started something else (a stream list or player) meanwhile.
        if waitingForSchedule, target == nil, quick == nil, kickoff == nil, event?.readyToPlay == true,
           let vid = autoplayVideoId, let choice = current.playTarget(for: vid, entry: entry) {
            waitingForSchedule = false
            playTitle(choice, fromStart: startAtBeginning)
        }
    }

    private var playDisabled: Bool {
        if kickoff != nil { return true }
        // A game is checked against its details first: a card can be out of date or leave out the time.
        if preview.isSportsEvent && !loaded { return true }
        return preview.type == "series" && (!loaded || (resumeVideo == nil && unclearEpisodes.isEmpty))
    }

    private var primaryLabel: String {
        if let kickoff {
            let time = Calendar.current.isDateInToday(kickoff)
                ? kickoff.formatted(date: .omitted, time: .shortened)
                : kickoff.formatted(.dateTime.weekday(.abbreviated).hour().minute())
            return "Starts \(time)"
        }
        if event?.live == true { return "Watch Live" }
        if !unclearEpisodes.isEmpty { return "Choose Episode" }
        // Resume only when Play really starts from the saved point (setting on, not past the credits).
        let resumes = resumeOn && model.startPosition(for: primaryTarget) > 0
        if let v = resumeVideo { return "\(resumes ? "Resume" : "Play") \(v.episodeLabel)" }
        return resumes ? "Resume" : "Play"
    }

    // MARK: Loading

    private func load() async {
        // A game that hasn't started opens with its start time instead of playing. Any game waits for its
        // details before playing: the card may be out of date (a "live" game moved to later) or have no time.
        if preview.startsLater { didAutoplay = true }
        if !didAutoplay, !preview.isSportsEvent, let requested = autoplayVideoId, preview.type == "movie" || preview.isLive,
           let movie = current.playTarget(for: requested, entry: entry) {
            didAutoplay = true
            playTitle(movie, fromStart: startAtBeginning)
        }
        if meta == nil {
            let base = preview.id
            let generation = TitleDetails.shared.generation
            var found = await AddonClient.meta(addons: model.addons, type: preview.type, id: base)
            guard !Task.isCancelled, generation == TitleDetails.shared.generation else { return }
            // Keep what the card knew (a game's start time) when the details leave it out.
            let event = WatcherEvent.merged(found?.event, preview.event)
            if preview.type == "series" { found = found?.filling(from: current) }
            found?.event = event
            meta = found
            if let meta { TitleDetails.shared.remember(meta) }
            loaded = true
            season = current.openingSeason(resume: resumeVideo, unclear: unclearEpisodes)
        }
        if !Task.isCancelled, !didAutoplay, let vid = autoplayVideoId {
            didAutoplay = true
            // Checked again with the full details: a game that hasn't started doesn't play, and a game plays
            // by itself only when it's confirmed live or its start time has passed with nothing saying it's
            // off (postponed, canceled). Otherwise Play and Check Again are offered.
            guard kickoff == nil else { return }
            if preview.isSportsEvent, event?.readyToPlay != true {
                waitingForSchedule = true
                return
            }
            if let choice = current.playTarget(for: vid, entry: entry) {
                playTitle(choice, fromStart: startAtBeginning)
            } else {
                // Several episodes match the saved one: nothing starts until the person picks.
                let matches = vid == "first" ? unclearEpisodes : current.episodeMatches(savedAs: vid)
                if matches.count > 1 {
                    if let first = matches.first { season = current.seasonGroup(first) }
                    askWhichEpisode(matches, then: startAtBeginning ? .startOver : .play)
                }
            }
        }
    }
}

struct EpisodeRow: View {
    let video: Video
    let progress: Double?
    let regular: Bool
    /// The artwork's width, chosen by the page so the text always has room.
    var thumbWidth: CGFloat = 132
    /// This episode's download, if it has one.
    var download: DownloadItem? = nil
    @Environment(\.dynamicTypeSize) private var typeSize

    private static let dateFormat: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        return f
    }()

    var body: some View {
        Group {
            if typeSize.isAccessibilitySize {
                // Very large text: artwork and play button on one line, the words underneath at full width.
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .center, spacing: 14) {
                        thumbnail
                        Spacer(minLength: 0)
                        playButton
                    }
                    text
                }
            } else {
                HStack(alignment: .center, spacing: 14) {
                    thumbnail
                    text.frame(maxWidth: .infinity, alignment: .leading)
                    playButton
                }
            }
        }
        .contentShape(Rectangle())
        .opacity(video.isUpcoming ? 0.6 : 1)
    }

    private var thumbnail: some View {
        ZStack(alignment: .bottom) {
            RemoteImage(url: video.thumbnail, placeholderText: video.episodeLabel)
                .frame(width: thumbWidth, height: thumbWidth * 9 / 16)
                .clipped()
            if let progress, progress > 0 {
                ProgressLine(value: progress).padding(.horizontal, 8).padding(.bottom, 7)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var text: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(titleLine)
                .font(.headline)
                .lineLimit(typeSize.isAccessibilitySize ? 4 : 2)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                if let date = video.releasedDate {
                    Text(video.isUpcoming ? "Coming \(Self.dateFormat.string(from: date))" : Self.dateFormat.string(from: date))
                        .font(.subheadline)
                        .foregroundStyle(video.isUpcoming ? Theme.accent : .secondary)
                }
                if let download {
                    switch download.state {
                    case .done:
                        Label("Downloaded", systemImage: "arrow.down.circle.fill")
                            .labelStyle(.iconOnly).foregroundStyle(Theme.accent)
                            .accessibilityLabel("Downloaded")
                    case .downloading:
                        Text("\(Int(download.progress * 100))%")
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(Theme.accent)
                            .accessibilityLabel("Downloading, \(Int(download.progress * 100)) percent")
                    case .failed:
                        EmptyView()
                    }
                }
            }
            // The episode's story fits on iPad; on iPhone press and hold for it.
            if regular, let overview = video.overview, !overview.isEmpty {
                Text(overview)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            }
        }
        .layoutPriority(1)
    }

    /// Kept at its size so it stays visible and easy to reach whatever the title's length.
    @ViewBuilder private var playButton: some View {
        if !video.isUpcoming {
            Image(systemName: "play.fill")
                .font(.footnote.weight(.bold))
                .frame(width: 38, height: 38)
                .background(Color.white.opacity(0.12), in: Circle())
                .overlay { Circle().strokeBorder(.white.opacity(0.15)) }
                .fixedSize()
                .accessibilityHidden(true)
        }
    }

    private var titleLine: String {
        if let e = video.episode { return video.title.isEmpty ? "Episode \(e)" : "\(e). \(video.title)" }
        return video.title.isEmpty ? video.episodeLabel : video.title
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
