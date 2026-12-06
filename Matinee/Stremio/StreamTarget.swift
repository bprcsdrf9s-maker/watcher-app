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
    var nextVideoId: String? { video.flatMap { meta.video(after: $0.id)?.id } }
    /// The episode after this one, for Next Episode.
    var nextTarget: StreamTarget? {
        guard let video, let next = meta.video(after: video.id) else { return nil }
        return StreamTarget(meta: meta, video: next)
    }
}
