import Foundation

/// What the stream picker is choosing streams for: a movie, or one episode of a series.
struct StreamTarget: Identifiable {
    let meta: MetaItem
    let video: Video?

    var videoId: String { video?.id ?? meta.playableVideoId }
    var id: String { videoId }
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
