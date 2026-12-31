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
    private func playTitle(_ choice: StreamTarget, fromStart: Bool = false) {
        // The schedule is checked again right before anything is looked up: a game never plays early.
        guard kickoff == nil, !choice.meta.startsLater else { return }
        // Whatever starts now replaces an Instant Play that was waiting on Check Again.
        waitingForSchedule = false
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
    @State private var similar: [MetaItem] = []
    @State private var people: [Person] = []
    /// The cast was looked up. (Until then it's the names the addon sent, and asked for again.)
    @State private var castAnswered = false
    @State private var showSummary = false
    @FocusState private var playFocused: Bool

    private var current: MetaItem {
        guard var details = meta else { return TitleDetails.shared.enriched(preview) }
        if !preview.alternateVideoIds.isEmpty { details.includeFiles(from: preview) }
        return details.named(like: preview).officiallyNamed
    }
    /// A deep version of the artwork's color, once it's known.
    private var pageColor: Color { ArtworkTint.shared.tint(for: current.backdrop ?? current.poster) ?? Theme.background }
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
        .background { TVBackdrop(meta: current, dim: 0.6, base: pageColor) }
        .animation(.easeOut(duration: 0.25), value: badges)
        .task(id: badgeKey) { await loadBadges() }
        .task(id: editionKey) { await loadEditions() }
        .animation(.easeOut(duration: 0.25), value: editions)
        .task(id: current.backdrop ?? current.poster) { await ArtworkTint.shared.load(current.backdrop ?? current.poster) }
        .task(id: current.id) { await ContentRatings.shared.load(current) }
        .fullScreenCover(item: $target) { t in
            TVStreamPickerView(target: t, restart: restart)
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
        .onAppear { playFocused = true }
    }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 20) {
            WatcherTitle(meta: current, size: 68, logoHeight: 174)
                .frame(maxWidth: 700, alignment: .leading)

            let line = TVText.metaLine(current)
            let rating = ContentRatings.shared.rating(for: current)
            if !line.isEmpty || rating != nil {
                HStack(spacing: 16) {
                    if let rating { RatingBadge(rating: rating) }
                    Text(line).font(.callout.weight(.medium)).foregroundStyle(.secondary)
                }
            }
            if !badges.isEmpty { QualityBadges(badges: badges) }
            if let kickoff {
                Label("Starts \(kickoff.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().hour().minute()))",
                      systemImage: "clock")
                    .font(.callout.weight(.semibold))
            }
            scheduleNote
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
            HStack(spacing: 30) {
                Button {
                    perform(.play)
                } label: {
                    Label(primaryLabel, systemImage: kickoff == nil ? "play.fill" : "clock")
                        .padding(.horizontal, 20)
                }
                .buttonStyle(.borderedProminent)
                .tint(.white)
                .foregroundStyle(.black)
                .focused($playFocused)
                .disabled(playDisabled)

                Button {
                    model.toggleLibrary(LibrarySeed(current))
                } label: {
                    let saved = entry?.isInLibrary ?? false
                    Label(saved ? "In My List" : "My List", systemImage: saved ? "checkmark" : "plus")
                        .labelStyle(.iconOnly)
                }
                .accessibilityLabel((entry?.isInLibrary ?? false) ? "Remove from My List" : "Add to My List")

                Menu {
                    Button("Choose Stream") { perform(.chooseStream) }
                    Button("Start Over") { perform(.startOver) }
                    if let entry, entry.isInContinueWatching {
                        Button("Mark as Watched") { model.markFinished(entry) }
                    }
                } label: { Label("More", systemImage: "ellipsis").labelStyle(.iconOnly) }
                .accessibilityLabel("More playback options")
                .disabled(playDisabled)

                if editions.count > 1 { editionMenu }
            }
            .padding(.top, 10)

            // How far in, right under the buttons.
            if let entry, entry.isInContinueWatching, entry.timeOffset > 1, entry.progress > 0 {
                HStack(spacing: 16) {
                    ProgressLine(value: entry.progress).frame(width: 420)
                    Text(entry.watcherTimeLabel)
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            if !loaded {
                ProgressView().padding(.top, 10)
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
                .font(.callout)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 820, alignment: .bottomLeading)
        .focusSection()
    }

    // MARK: Episodes

    private var episodes: some View {
        VStack(alignment: .leading, spacing: 10) {
            ScrollView(.horizontal, showsIndicators: false) {
                // Same groups as iPhone and iPad: the buttons, the highlighted one and the list always agree.
                HStack(spacing: 24) {
                    ForEach(current.seasons, id: \.self) { s in
                        Button {
                            season = s
                        } label: {
                            Text(current.seasonName(s))
                                .fontWeight(current.shownSeason(season) == s ? .bold : .regular)
                        }
                        .tint(current.shownSeason(season) == s ? Theme.accent : nil)
                    }
                }
                .padding(.vertical, 20)
            }
            .scrollClipDisabled()
            .focusSection()

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: TVSize.itemSpacing) {
                    let savedEpisode = current.episode(savedAs: entry?.videoId).video?.id
                    ForEach(current.videos(inSeason: current.shownSeason(season))) { video in
                        TVEpisodeCard(video: video,
                                      progress: savedEpisode == video.id ? entry?.progress : nil,
                                      isNext: savedEpisode == video.id) {
                            playTitle(episodeTarget(video))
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
    /// The video Play would start, once the page knows it (a movie, or the episode to continue).
    private var badgeKey: String? {
        guard loaded, !current.isLive, !current.isSportsEvent, kickoff == nil,
              !current.hasEpisodes || resumeVideo != nil else { return nil }
        guard !current.missingEpisodes, !model.addons.isEmpty else { return nil }
        return TitleQuality.shared.key(primaryTarget, addons: model.addons)
    }

    /// "Version: Theatrical": which cut Play starts. Saved for the title (a show's covers its episodes).
    private var editionMenu: some View {
        let chosen = EditionChoice.shared.current(for: current.id, available: editions) ?? editions[0]
        return Menu {
            Picker("Version", selection: Binding(get: { chosen },
                                                 set: { EditionChoice.shared.pick($0, for: current.id) })) {
                ForEach(editions) { Text($0.label).tag($0) }
            }
        } label: {
            Label("Version: \(chosen.label)", systemImage: "film.stack")
        }
        .accessibilityLabel("Version, \(chosen.label)")
        .disabled(playDisabled)
    }

    /// The video Play would start, without the version picked: changing the version keeps the menu.
    private var editionKey: String? {
        guard badgeKey != nil else { return nil }
        return primaryTarget.videoId + "|" + model.addons.map(\.transportUrl).joined(separator: ",")
    }

    /// Reads which cuts the streams come in. Uses the same lookup Play starts from, so it also gets Play ready.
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
    }

    private func loadBadges() async {
        guard badgeKey != nil else { badges = []; return }
        badges = []
        if let hit = TitleQuality.shared.remembered(for: primaryTarget, addons: model.addons) {
            badges = hit
            return
        }
        try? await Task.sleep(for: .milliseconds(600))
        guard !Task.isCancelled else { return }
        let found = await TitleQuality.shared.badges(for: primaryTarget, addons: model.addons)
        guard !Task.isCancelled else { return }
        badges = found
    }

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
            .font(.callout.weight(.semibold))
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
            let generation = TitleDetails.shared.generation
            var found = await AddonClient.meta(addons: model.addons, type: preview.type, id: preview.id)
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
                    .font(.watcher(.title2))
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
