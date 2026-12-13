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
    var resumeVideoId: String { savedVideoId ?? videoId }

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
