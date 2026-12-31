import Foundation
import Observation

/// Streams for one video, fetched from every stream addon at once.
@MainActor
@Observable
final class StreamsModel {
    struct AddonStreams: Identifiable {
        let addon: AddonDescriptor
        var streams: [StreamItem] = []
        var loading = true
        var failed = false
        var id: String { addon.transportUrl }
    }

    private(set) var groups: [AddonStreams] = []
    private(set) var started = false
    private(set) var responseCount = 0
    /// The movie or show these streams are for, so the version picked for it (Theatrical, Unrated) applies.
    private(set) var titleId = ""

    /// The cuts the working streams come in, theatrical first. One or none means there's nothing to pick.
    var editions: [Edition] { Edition.available(in: working) }

    /// What Play can choose from. (The stream list still shows a file named after another title, and says so.)
    private var working: [StreamItem] { TitleNames.fitting(groups.flatMap(\.streams).filter(\.isWorking), by: \.fit) }

    var edition: Edition? { EditionChoice.shared.current(for: titleId, available: editions) }

    var allLoaded: Bool { groups.allSatisfy { !$0.loading } }

    /// The user may deliberately choose an alternative in the manual picker.
    var missingChoice: Edition? {
        guard allLoaded, let wanted = EditionChoice.shared.picked(for: titleId),
              !editions.isEmpty, !editions.contains(wanted) else { return nil }
        return wanted
    }

    private var live = false

    /// Select a cut before applying probe results. A failed probe may rule out a file,
    /// but it cannot grant permission to switch versions.
    func candidates(matching cut: Edition? = nil) -> [StreamItem] {
        let working = working
        let pool = live ? working : Edition.matching(working, preferred: cut ?? EditionChoice.shared.picked(for: titleId))
        return pool.filter { !ProbeCache.shared.isUnplayable($0, isTitle: true, isLive: live) }
    }

    var best: StreamItem? {
        BestStream.pick(candidates(), probe: { ProbeCache.shared.file(for: $0) })
    }

    /// The streams to list for an addon: only working ones unless everything is being shown.
    func visible(_ group: AddonStreams, showAll: Bool) -> [StreamItem] {
        let list = showAll ? group.streams : group.streams.filter(\.isWorking)
        // With one working cut there is no edition picker to reveal other hidden rows.
        guard !showAll || editions.count > 1, let edition else { return list }
        return list.filter { Edition.of($0) == edition }
    }

    /// How many streams the filter is hiding across all addons.
    func hiddenCount(showAll: Bool) -> Int {
        showAll ? 0 : groups.reduce(0) { $0 + $1.streams.count - $1.streams.filter(\.isWorking).count }
    }

    /// The one lookup for this video. Everyone sharing this model (the page's quality badges, Play, the stream
    /// list) waits on it, instead of a second caller reading a half-filled list and moving on.
    @ObservationIgnored private var lookup: Task<Void, Never>?

    func load(addons: [AddonDescriptor], for target: StreamTarget) async {
        if let lookup {
            await lookup.value
            return
        }
        live = target.meta.isLive
        started = true
        // The version picked is kept under the movie's or show's own id.
        titleId = EditionChoice.titleId(target.meta.id)
        let type = target.meta.type
        let original = SpokenLanguages.ofCountry(target.meta.country), minutes = target.meta.minutes
        let names = [target.meta.displayName, target.video?.title ?? ""].filter { !$0.isEmpty }
        let ids = target.streamVideoIds
        // A video without its numbers can't be told from its neighbors by name.
        let unnumbered = target.video != nil && (target.video?.season == nil || target.video?.episode == nil)
        let known = live || unnumbered ? (names: [], years: []) : OfficialNames.shared.all(for: target.meta)
        let plans = addons.compactMap { addon -> (addon: AddonDescriptor, ids: [String])? in
            let accepted = ids.filter { addon.supports(resource: "stream", type: type, id: $0) }
            guard !accepted.isEmpty else { return nil }
            return (addon, accepted)
        }
        groups = plans.map { AddonStreams(addon: $0.addon) }
        let season = target.video?.season, episode = target.video?.episode
        // Hundreds of file names can come back: they're compared here, off the main thread.
        let fetch: @Sendable (AddonDescriptor, String) async -> [StreamItem]? = { addon, id in
            guard var list = try? await AddonClient.streams(addon, type: type, videoId: id) else { return nil }
            for i in list.indices {
                list[i].fit = TitleNames.fit(file: list[i].filename ?? "", names: known.names, years: known.years, season: season, episode: episode)
            }
            return list
        }
        let task = Task { @MainActor [weak self] in
            // Fetch at most two files per provider at a time. Keep provider and file order
            // stable even when the second answer arrives first.
            await withTaskGroup(of: (Int, Int, [StreamItem]?).self) { group in
                var answers = plans.map { Array<[StreamItem]?>(repeating: nil, count: $0.ids.count) }
                var pending = plans.map { $0.ids.count }
                var scheduled = plans.map { min(2, $0.ids.count) }
                for i in plans.indices {
                    for j in 0..<scheduled[i] {
                        let plan = plans[i]
                        group.addTask { (i, j, await fetch(plan.addon, plan.ids[j])) }
                    }
                }
                while let (i, j, result) = await group.next() {
                    guard let self, !Task.isCancelled else { group.cancelAll(); break }
                    let plan = plans[i]
                    if scheduled[i] < plan.ids.count {
                        let k = scheduled[i]
                        scheduled[i] += 1
                        group.addTask { (i, k, await fetch(plan.addon, plan.ids[k])) }
                    }
                    pending[i] -= 1
                    self.responseCount += 1
                    if var result {
                        for index in result.indices {
                            result[index].lookedUpFor = names
                            result[index].originalLanguage = original
                            result[index].minutes = minutes
                            result[index].sourceVideoId = plan.ids[j]
                        }
                        answers[i][j] = result
                        var seen = Set<StreamItem.RequestKey>()
                        self.groups[i].streams = answers[i].compactMap { $0 }.flatMap { $0 }.filter { stream in
                            guard plan.ids.count > 1, let key = StreamItem.RequestKey(stream) else { return true }
                            return seen.insert(key).inserted
                        }
                    }
                    self.groups[i].loading = pending[i] > 0
                    self.groups[i].failed = pending[i] == 0 && answers[i].allSatisfy { $0 == nil }
                }
            }
        }
        lookup = task
        await task.value
    }
}

/// Stream lists fetched in the last couple of minutes, shared by everything that asks for the same video: the
/// title page's quality badges look up (and open) the streams Play would use, so pressing Play right after starts
/// from that answer instead of asking every addon again.
@MainActor
final class StreamPrefetch {
    static let shared = StreamPrefetch()

    private var lists: [String: (model: StreamsModel, at: Date)] = [:]
    /// Debrid links stay good well past this; addon answers rarely change within it.
    private let lifetime: TimeInterval = 150

    func model(for target: StreamTarget, addons: [AddonDescriptor]) -> StreamsModel {
        let now = Date()
        lists = lists.filter { now.timeIntervalSince($0.value.at) < lifetime }
        let key = MediaRules.badgeKey(type: target.meta.type, videoID: target.videoId, height: 0,
                                      providers: [target.meta.id] + target.streamVideoIds + addons.map(\.transportUrl))
        // An empty answer from one provider must not hide a temporary failure from
        // the provider with the requested cut. Still share in-flight lookups.
        if let found = lists[key] {
            let model = found.model
            if !model.allLoaded || !model.groups.contains(where: \.failed) || !model.candidates().isEmpty {
                return model
            }
        }
        let fresh = StreamsModel()
        lists[key] = (fresh, now)
        return fresh
    }
}
