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
    /// The movie or show these streams are for, so the version picked for it (Theatrical, Unrated) applies.
    private(set) var titleId = ""

    /// The cuts the working streams come in, theatrical first. One or none means there's nothing to pick.
    var editions: [Edition] { Edition.available(in: groups.flatMap(\.streams).filter(\.isWorking)) }

    /// The cut Play uses: the one picked for this title, else the theatrical cut. Nil when there's no choice.
    var edition: Edition? { EditionChoice.shared.current(for: titleId, available: editions) }

    var allLoaded: Bool { groups.allSatisfy { !$0.loading } }

    /// The highest-quality stream that plays right away; see BestStream for the order of preference.
    /// Files that were opened count by what they really contain, and dead ones are left out.
    var best: StreamItem? {
        let probes = ProbeCache.shared
        let pool = groups.flatMap(\.streams).filter {
            $0.isWorking && !probes.isUnplayable($0, isTitle: true, isLive: false)
        }
        return BestStream.pick(EditionChoice.shared.filter(pool, for: titleId), probe: { probes.file(for: $0) })
    }

    /// The streams to list for an addon: only working ones unless everything is being shown.
    func visible(_ group: AddonStreams, showAll: Bool) -> [StreamItem] {
        let list = showAll ? group.streams : group.streams.filter(\.isWorking)
        guard let edition else { return list }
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
        started = true
        // The version picked is kept under the movie's or show's own id.
        titleId = EditionChoice.titleId(target.meta.id)
        let type = target.meta.type, videoId = target.videoId
        let original = SpokenLanguages.ofCountry(target.meta.country), minutes = target.meta.minutes
        let names = [target.meta.displayName, target.video?.title ?? ""].filter { !$0.isEmpty }
        let targets = AddonClient.streamAddons(addons, type: type, videoId: videoId)
        groups = targets.map { AddonStreams(addon: $0) }
        let task = Task { @MainActor [weak self] in
            await withTaskGroup(of: (Int, [StreamItem]?).self) { group in
                for (i, addon) in targets.enumerated() {
                    group.addTask {
                        (i, try? await AddonClient.streams(addon, type: type, videoId: videoId))
                    }
                }
                for await (i, result) in group {
                    guard let self else { continue }
                    self.groups[i].loading = false
                    guard var result else { self.groups[i].failed = true; continue }
                    for j in result.indices {
                        result[j].lookedUpFor = names
                        result[j].originalLanguage = original
                        result[j].minutes = minutes
                    }
                    self.groups[i].streams = result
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
        let key = "\(target.meta.type)|\(target.videoId)|\(addons.map(\.transportUrl).joined(separator: ","))"
        // An answer where every addon failed (offline a moment ago) is asked again.
        if let found = lists[key], !(found.model.allLoaded && !found.model.groups.isEmpty
                                     && found.model.groups.allSatisfy(\.failed)) {
            return found.model
        }
        let fresh = StreamsModel()
        lists[key] = (fresh, now)
        return fresh
    }
}
