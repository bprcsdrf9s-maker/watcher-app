import Foundation
import Observation

// MARK: - Details looked up for posters

/// Full details for titles that came from a catalog, Library or Continue Watching without a summary.
/// Poster previews, the Home hero and the Apple TV info bar ask here, so each title is looked up once.
@MainActor
@Observable
final class TitleDetails {
    static let shared = TitleDetails()

    private var details: [String: MetaItem] = [:]
    /// "New Episode" / "New Season" for shows with an episode out this week, worked out when details arrive.
    private var freshLabels: [String: String] = [:]
    private var inFlight: Set<String> = []
    /// Lookups that found nothing, and when. Tried again after `retryAfter`, so a title isn't stuck
    /// without its details (or a series without its episode list) for the rest of the session.
    private var missing: [String: Date] = [:]
    private let retryAfter: TimeInterval = 30
    @ObservationIgnored private var order: [String] = []
    private let limit = 300
    private(set) var generation = UUID()

    func reset() {
        generation = UUID()
        details.removeAll()
        freshLabels.removeAll()
        missing.removeAll()
        inFlight.removeAll()
        order.removeAll()
    }

    private func key(_ meta: MetaItem) -> String { "\(meta.type)|\(meta.id)" }

    /// The item with any looked-up details filled in.
    func enriched(_ meta: MetaItem) -> MetaItem {
        guard let found = details[key(meta)] else { return meta.officiallyNamed }
        return meta.filling(from: found).officiallyNamed
    }

    func summary(for meta: MetaItem) -> String? {
        guard meta.needsSummary, let found = details[key(meta)] else { return meta.summary }
        return meta.filling(from: found).summary
    }

    func isLookingUp(_ meta: MetaItem) -> Bool { inFlight.contains(key(meta)) }

    /// The ribbon for a show's poster: "New Episode" or "New Season" when one came out in the last 7 days.
    func freshEpisodeLabel(for meta: MetaItem) -> String? {
        guard meta.type == "series" else { return nil }
        return freshLabels[key(meta)]
    }

    /// Looks up the episode lists of these shows (a few at a time) so their posters can show New Episode.
    func prefetchEpisodes(_ metas: [MetaItem], addons: [AddonDescriptor]) async {
        let epoch = generation
        let shows = metas.filter { $0.type == "series" && details[key($0)] == nil }.prefix(40)
        guard !shows.isEmpty, !addons.isEmpty else { return }
        var queue = Array(shows)
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<min(4, queue.count) {
                let next = queue.removeFirst()
                group.addTask { await self.ensure(next, addons: addons, episodes: true, generation: epoch) }
            }
            while await group.next() != nil {
                guard !Task.isCancelled, !queue.isEmpty else { continue }
                let next = queue.removeFirst()
                group.addTask { await self.ensure(next, addons: addons, episodes: true, generation: epoch) }
            }
        }
    }

    /// The lookup ran and found nothing for this title.
    func lookupFailed(_ meta: MetaItem) -> Bool { missing[key(meta)] != nil && !inFlight.contains(key(meta)) }

    /// The full details are here (from a lookup or a title page), so an empty episode list is the real answer.
    func hasDetails(_ meta: MetaItem) -> Bool { details[key(meta)] != nil }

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
        // Still loading only until the details arrive or the lookup fails. A series whose details came
        // back with no episodes isn't "loading" forever: it shows View Details, as the details page can't play it.
        let pending = item.type == "series" && item.videos.isEmpty && !hasDetails(meta) && !lookupFailed(meta)
        let action = item.mainAction(requested: requested, entry: entry, event: event(for: meta),
                                     episodesPending: pending, detailsFailed: lookupFailed(meta),
                                     startsPartway: startsPartway)
        return (action, requested)
    }

    /// Looks the title up if it has no summary yet, or only the start of one (or, with `episodes`, a series with no episode list yet).
    func ensure(_ meta: MetaItem, addons: [AddonDescriptor], episodes: Bool = false, generation expected: UUID? = nil) async {
        guard expected == nil || expected == generation else { return }
        let epoch = generation
        let k = key(meta)
        // A series needs its episode list once: details already looked up with no episodes are the answer.
        let needsEpisodes = episodes && meta.type == "series" && meta.videos.isEmpty && details[k] == nil
        let recentlyFailed = missing[k].map { Date().timeIntervalSince($0) < retryAfter } ?? false
        let shortened = meta.summaryCutOff && details[k] == nil
        guard summary(for: meta) == nil || shortened || needsEpisodes, !inFlight.contains(k), !recentlyFailed,
              !addons.isEmpty else { return }
        guard !Task.isCancelled else { return }
        inFlight.insert(k)
        defer { if epoch == generation { inFlight.remove(k) } }
        let answer = await AddonClient.meta(addons: addons, type: meta.type, id: meta.id)
        guard epoch == generation, !Task.isCancelled else { return }
        if var found = answer {
            // A game's status is merged with the card once, as it arrives (the same rule as the details page).
            found.event = WatcherEvent.merged(found.event, meta.event)
            if found.missingEpisodes, let existing = details[k], !existing.videos.isEmpty {
                found = found.filling(from: existing)
            }
            remember(found, as: k)
        } else {
            missing[k] = Date()
        }
    }

    /// Keeps a title page's full answer so posters for the same title show its summary right away.
    func remember(_ meta: MetaItem) { remember(meta, as: key(meta)) }

    private func remember(_ meta: MetaItem, as k: String) {
        if details[k] == nil { order.append(k) }
        details[k] = meta
        // Every poster reads these labels: only a real change redraws them.
        let label = meta.freshEpisodeLabel()
        if freshLabels[k] != label { freshLabels[k] = label }
        missing[k] = nil
        if order.count > limit {
            let drop = order.prefix(order.count - limit)
            for old in drop {
                details[old] = nil
                if freshLabels[old] != nil { freshLabels[old] = nil }
            }
            order.removeFirst(drop.count)
        }
    }
}
