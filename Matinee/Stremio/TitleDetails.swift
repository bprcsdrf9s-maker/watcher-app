import Foundation
import Observation

// MARK: - Filling in missing details

extension Optional where Wrapped == String {
    /// True when there's no text worth showing.
    fileprivate var isMissingText: Bool {
        (self ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

extension MetaItem {
    /// The summary, or nil if there's no real text.
    var summary: String? {
        guard let d = description?.trimmingCharacters(in: .whitespacesAndNewlines), !d.isEmpty else { return nil }
        return d
    }

    /// True when the summary, or a released episode's summary, is still missing.
    var needsDetails: Bool {
        if description.isMissingText { return true }
        return videos.contains { $0.overview.isMissingText && !$0.isUpcoming }
    }

    /// This item with anything it's missing taken from `other`, another addon's answer for the same title.
    /// Nothing this item already has is replaced.
    func filling(from other: MetaItem) -> MetaItem {
        var m = self
        if m.name.isEmpty { m.name = other.name }
        if m.description.isMissingText { m.description = other.description }
        if m.poster == nil { m.poster = other.poster }
        if m.background == nil { m.background = other.background }
        if m.logo == nil { m.logo = other.logo }
        if m.releaseInfo.isMissingText { m.releaseInfo = other.releaseInfo }
        if m.runtime.isMissingText { m.runtime = other.runtime }
        if m.imdbRating.isMissingText { m.imdbRating = other.imdbRating }
        if m.genres.isEmpty { m.genres = other.genres }
        if m.directors.isEmpty { m.directors = other.directors }
        if m.writers.isEmpty { m.writers = other.writers }
        if m.cast.isEmpty { m.cast = other.cast }
        if m.popularity == nil { m.popularity = other.popularity }
        if m.defaultVideoId == nil { m.defaultVideoId = other.defaultVideoId }
        m.event = WatcherEvent.merged(m.event, other.event)

        if m.videos.isEmpty {
            m.videos = other.videos
        } else if !other.videos.isEmpty {
            // Episode ids differ between addons, so fall back to matching season and episode numbers.
            var byId: [String: Video] = [:]
            var byNumber: [String: Video] = [:]
            for v in other.videos {
                if byId[v.id] == nil { byId[v.id] = v }
                if let s = v.season, let e = v.episode, byNumber["\(s):\(e)"] == nil { byNumber["\(s):\(e)"] = v }
            }
            m.videos = m.videos.map { v in
                let key = v.season.flatMap { s in v.episode.map { "\(s):\($0)" } }
                guard let match = byId[v.id] ?? key.flatMap({ byNumber[$0] }) else { return v }
                var filled = v
                if filled.overview.isMissingText { filled.overview = match.overview }
                if filled.thumbnail == nil { filled.thumbnail = match.thumbnail }
                if filled.title.isEmpty { filled.title = match.title }
                return filled
            }
        }
        return m
    }
}

// MARK: - Details looked up for posters

/// Full details for titles that came from a catalog, Library or Continue Watching without a summary.
/// Poster previews, the Home hero and the Apple TV info bar ask here, so each title is looked up once.
@MainActor
@Observable
final class TitleDetails {
    static let shared = TitleDetails()

    private var details: [String: MetaItem] = [:]
    private var inFlight: Set<String> = []
    @ObservationIgnored private var missing: Set<String> = []
    @ObservationIgnored private var order: [String] = []
    private let limit = 300

    private func key(_ meta: MetaItem) -> String { "\(meta.type)|\(meta.id)" }

    /// The item with any looked-up details filled in.
    func enriched(_ meta: MetaItem) -> MetaItem {
        guard let found = details[key(meta)] else { return meta }
        return meta.filling(from: found)
    }

    func summary(for meta: MetaItem) -> String? {
        meta.summary ?? details[key(meta)]?.summary
    }

    func isLookingUp(_ meta: MetaItem) -> Bool { inFlight.contains(key(meta)) }

    /// The lookup ran and found nothing for this title.
    func lookupFailed(_ meta: MetaItem) -> Bool { missing.contains(key(meta)) && !inFlight.contains(key(meta)) }

    /// A game's status for the buttons on Home: the looked-up details (newer) over the card, the same way
    /// the details page merges its fresh answer over the card.
    func event(for meta: MetaItem) -> WatcherEvent? {
        WatcherEvent.merged(details[key(meta)]?.event, meta.event)
    }

    /// What the main button on Home does for `meta`, judged as the details page will after Select.
    /// Call `ensure(meta, addons:, episodes: true)` alongside it so a series' episode list gets looked up.
    func mainAction(for meta: MetaItem, entry: LibraryEntry?,
                    startsPartway: (StreamTarget) -> Bool) -> (action: MainAction, requested: String) {
        let item = enriched(meta)
        let requested = item.mainRequest(entry: entry)
        let pending = item.type == "series" && item.videos.isEmpty && !lookupFailed(meta)
        let action = item.mainAction(requested: requested, entry: entry, event: event(for: meta),
                                     episodesPending: pending, detailsFailed: lookupFailed(meta),
                                     startsPartway: startsPartway)
        return (action, requested)
    }

    /// Looks the title up if it has no summary yet (or, with `episodes`, a series with no episode list yet).
    func ensure(_ meta: MetaItem, addons: [AddonDescriptor], episodes: Bool = false) async {
        let k = key(meta)
        let needsEpisodes = episodes && meta.type == "series" && enriched(meta).videos.isEmpty
        guard summary(for: meta) == nil || needsEpisodes, !inFlight.contains(k), !missing.contains(k),
              !addons.isEmpty else { return }
        inFlight.insert(k)
        let found = await AddonClient.meta(addons: addons, type: meta.type, id: meta.id)
        inFlight.remove(k)
        if let found { remember(found, as: k) } else { missing.insert(k) }
    }

    /// Keeps a title page's full answer so posters for the same title show its summary right away.
    func remember(_ meta: MetaItem) { remember(meta, as: key(meta)) }

    private func remember(_ meta: MetaItem, as k: String) {
        if details[k] == nil { order.append(k) }
        details[k] = meta
        missing.remove(k)
        if order.count > limit {
            let drop = order.prefix(order.count - limit)
            for old in drop { details[old] = nil }
            order.removeFirst(drop.count)
        }
    }
}
