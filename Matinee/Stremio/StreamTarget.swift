import Foundation

/// What the stream picker is choosing streams for: a movie, or one episode of a series.
struct StreamTarget: Identifiable {
    let meta: MetaItem
    let video: Video?

    var videoId: String { video?.id ?? meta.playableVideoId }
    var id: String { videoId }

    /// The first ID owns progress. Grouped movie files can still have their own stream URLs.
    var streamVideoIds: [String] {
        guard video == nil, meta.type == "movie", !meta.hasEpisodes else { return [videoId] }
        return [videoId] + meta.alternateVideoIds.filter { $0 != videoId }
    }
    var subtitle: String? {
        guard let video else { return nil }
        return video.title.isEmpty ? video.episodeLabel : "\(video.episodeLabel) · \(video.title)"
    }
    /// The id the library saved this episode under, when the addon has since renamed it.
    /// The saved time is looked up with it.
    var savedVideoId: String? = nil
    /// The names this video's saved position can be under: its current id first, then the old one.
    var resumeLookupIds: [String] {
        guard let savedVideoId, savedVideoId != videoId else { return [videoId] }
        return [videoId, savedVideoId]
    }

    /// The next episode once it's out. An unreleased one is never looked up, counted down to,
    /// or saved as "Up next".
    private var releasedNext: Video? {
        guard let video, let next = meta.video(after: video.id), !next.isUpcoming else { return nil }
        return next
    }
    var nextVideoId: String? { releasedNext?.id }
    /// The episode after this one, for Next Episode.
    var nextTarget: StreamTarget? { releasedNext.map { StreamTarget(meta: meta, video: $0) } }
}

extension StreamTarget {
    /// `video`, remembering the library's saved id when `video` is the renamed form of it.
    init(meta: MetaItem, video: Video?, saved: String?) {
        self.init(meta: meta, video: video)
        if let saved, let video, video.id != saved, meta.episode(savedAs: saved).video?.id == video.id {
            savedVideoId = saved
        }
    }
}

extension MetaItem {
    /// The episode to continue: the library's current one (matched by season and episode if the addon
    /// renamed it), else the first regular episode. Nil when several episodes match the saved one, so
    /// the person has to choose.
    func continueEpisode(entry: LibraryEntry?) -> Video? {
        guard hasEpisodes else { return nil }
        let saved = episode(savedAs: entry?.videoId)
        if let video = saved.video { return video }
        if saved.ambiguous { return nil }
        return sortedVideos.first { ($0.season ?? 0) > 0 } ?? sortedVideos.first
    }

    /// What Play starts for a requested video id (or "first"): the details page and the Home banner both
    /// use this, so the banner's Play/Resume matches what plays. Nil when the episode list isn't known yet
    /// or the saved episode is ambiguous.
    func playTarget(for requested: String, entry: LibraryEntry?) -> StreamTarget? {
        if type == "movie" || isLive || (!hasEpisodes && type != "series") {
            var movie = self
            if requested != id {
                movie.defaultVideoId = requested
            } else if movie.defaultVideoId == nil, let entry, entry.isInContinueWatching {
                movie.defaultVideoId = entry.videoId
            }
            return StreamTarget(meta: movie, video: nil)
        }
        if let video = episode(savedAs: requested).video {
            return StreamTarget(meta: self, video: video, saved: requested)
        }
        if requested == "first", let video = continueEpisode(entry: entry) {
            return StreamTarget(meta: self, video: video, saved: entry?.videoId)
        }
        return nil
    }
}

// MARK: - The main button on Home

/// What a title's main button on Home does (the iPhone and iPad banner and the Apple TV featured title).
/// Decided with the same rules the details page uses after Select, so the label always matches the action.
enum MainAction: Equatable {
    case resume, play, watchLive, chooseEpisode, episodes, viewDetails

    var title: String {
        switch self {
        case .resume: return "Resume"
        case .play: return "Play"
        case .watchLive: return "Watch Live"
        case .chooseEpisode: return "Choose Episode"
        case .episodes: return "Episodes"
        case .viewDetails: return "View Details"
        }
    }

    var symbol: String {
        switch self {
        case .resume, .play, .watchLive: return "play.fill"
        case .chooseEpisode, .episodes: return "list.bullet"
        case .viewDetails: return "info.circle"
        }
    }

    /// Whether the button asks the details page to start playback. View Details only opens the page,
    /// so a game that isn't ready can never start from it later.
    var autoplays: Bool { self != .viewDetails }
}

extension MetaItem {
    /// The video id the main button asks the details page to play: the saved episode or movie when the
    /// title is in Continue Watching, else "first" for a series (its first regular episode) or the movie.
    func mainRequest(entry: LibraryEntry?) -> String {
        let next = type == "series" ? "first" : playableVideoId
        return entry?.isInContinueWatching == true ? (entry?.videoId ?? next) : next
    }

    /// What the main button does for this title (already filled in with any looked-up details).
    /// - event: the game's status, the looked-up details over the card, as the details page merges them.
    /// - episodesPending: a series whose episode list is still being looked up.
    /// - detailsFailed: the lookup found nothing, so the details page can't pick an episode either.
    /// - startsPartway: whether Play would start this target from a saved position (setting on, past the
    ///   start, before the credits): the same question the details page and player ask.
    func mainAction(requested: String, entry: LibraryEntry?, event: WatcherEvent?, episodesPending: Bool,
                    detailsFailed: Bool, startsPartway: (StreamTarget) -> Bool) -> MainAction {
        if isSportsEvent {
            // The details page never starts a game early, nor one that's off or has no clear status:
            // it shows the start time or Check Again instead.
            guard let event, !event.startsLater, event.readyToPlay else { return .viewDetails }
            return event.live ? .watchLive : .play
        }
        if let target = playTarget(for: requested, entry: entry) {
            return startsPartway(target) ? .resume : .play
        }
        if hasEpisodes {
            // No single episode to start: the details page asks which one (several matches) or shows the list.
            let saved = requested == "first" ? entry?.videoId : requested
            return episodeMatches(savedAs: saved).count > 1 ? .chooseEpisode : .episodes
        }
        if type == "series" {
            // Without an episode list the details page can't play anything.
            if detailsFailed || !episodesPending { return .viewDetails }
            // Still loading: judged by the saved episode's id, the one Select will ask for. The label is
            // checked again the moment the list arrives.
            guard requested != "first" else { return .play }
            var probe = StreamTarget(meta: self, video: nil)
            probe.savedVideoId = requested
            return startsPartway(probe) ? .resume : .play
        }
        return .play
    }
}

/// One early lookup and two spaced retries. A real end event gets a last chance
/// even when the early lookups all failed, without polling every player tick.
struct NextEpisodeAttempts {
    private var attempts = 0
    private var nextTry = Date.distantPast
    private var finalAttempt = false

    mutating func start(atEnd: Bool, now: Date = Date()) -> Bool {
        if atEnd {
            guard !finalAttempt else { return false }
            finalAttempt = true
            return true
        }
        guard attempts < 3, now >= nextTry else { return false }
        attempts += 1
        nextTry = now.addingTimeInterval(attempts == 1 ? 15 : 30)
        return true
    }
}
