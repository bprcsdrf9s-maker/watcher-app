import Foundation
import Observation

/// Loads the Board's catalog rows.
@MainActor
@Observable
final class HomeModel {
    struct Row: Identifiable {
        let addon: AddonDescriptor
        let catalog: ManifestCatalog
        var items: [MetaItem]
        var id: String { addon.transportUrl + "|" + catalog.type + "|" + catalog.id }
        var title: String { catalog.title(addonName: addon.manifest.name) }
    }

    private(set) var rows: [Row] = []
    /// The addon rows Home shows: all of them, or just one list of movies and one of shows.
    func shownRows(all: Bool) -> [Row] {
        all ? rows : ManifestCatalog.homePicks(rows.map(\.catalog)).map { rows[$0] }
    }
    private(set) var loading = false
    /// How many lists didn't answer in the last load. An empty answer isn't a failure.
    private(set) var failures = 0
    /// True once a load has finished, so "nothing here" isn't shown before anything answered.
    private(set) var answered = false
    @ObservationIgnored private var loadedKey = ""
    /// The lists still to answer, and when the others last did.
    @ObservationIgnored private var unanswered: Set<String> = []
    @ObservationIgnored private var answeredAt: [String: Date] = [:]

    typealias Board = (addon: AddonDescriptor, catalog: ManifestCatalog)

    private static func id(_ board: Board) -> String {
        Row(addon: board.addon, catalog: board.catalog, items: []).id
    }

    /// Loads every list, or, when they're here already, only the ones that didn't answer the last time. A list
    /// that doesn't answer keeps the titles it had. Returns whether all of them have answered.
    @discardableResult
    func load(_ boards: [Board], force: Bool = false) async -> Bool {
        guard !boards.isEmpty else { return true }
        let key = boards.map(Self.id).joined()
        if force || key != loadedKey {
            loadedKey = key
            unanswered = Set(boards.map(Self.id))
            loading = rows.isEmpty
        } else if !answered {
            loading = rows.isEmpty
        }
        let asked = boards.filter { unanswered.contains(Self.id($0)) }
        guard !asked.isEmpty else { return true }
        let results = await fetch(asked)
        // A newer load, for other lists, is on its way.
        guard key == loadedKey else { return true }
        // Home was left before this finished: what's missing is asked for again when it's back.
        if Task.isCancelled {
            loading = false
            return false
        }
        var titles = Dictionary(rows.map { ($0.id, $0.items) }, uniquingKeysWith: { first, _ in first })
        let now = Date()
        for (i, board) in asked.enumerated() {
            let id = Self.id(board)
            if case let answer?? = results[i] {
                titles[id] = answer
                answeredAt[id] = now
                unanswered.remove(id)
            } else if board.catalog.isSports, now.timeIntervalSince(answeredAt[id] ?? .distantPast) > 600 {
                titles[id] = nil   // games from a while ago aren't live anymore
            }
        }
        rows = boards.compactMap { board in
            guard let items = titles[Self.id(board)], !items.isEmpty else { return nil }
            return Row(addon: board.addon, catalog: board.catalog, items: items)
        }
        failures = unanswered.count
        answered = true
        loading = false
        return unanswered.isEmpty
    }

    /// The first list, in order, that has anything: asks a few lists at a time and stops as soon as one
    /// has games, so a fifth (or tenth) list still fills the row when the ones before it are empty.
    func loadFirstWithItems(_ boards: [Board], batch: Int = 3) async {
        guard !boards.isEmpty else {
            rows = []
            failures = 0
            return
        }
        loading = rows.isEmpty
        var failed = 0
        var found: Row?
        var start = 0
        while found == nil, start < boards.count {
            let chunk = Array(boards[start..<min(start + batch, boards.count)])
            let results = await fetch(chunk)
            if Task.isCancelled {
                loading = false
                return
            }
            for (i, board) in chunk.enumerated() {
                guard let answer = results[i] else { continue }
                guard let items = answer else { failed += 1; continue }
                if found == nil, !items.isEmpty {
                    found = Row(addon: board.addon, catalog: board.catalog, items: items)
                }
            }
            start += batch
        }
        rows = found.map { [$0] } ?? []
        failures = found == nil ? failed : 0
        answered = true
        loading = false
    }

    /// Each list's items by position, or nil inside when that list's request failed.
    private func fetch(_ boards: [Board]) async -> [Int: [MetaItem]?] {
        await withTaskGroup(of: (Int, [MetaItem]?).self) { group in
            for (i, board) in boards.enumerated() {
                group.addTask {
                    do { return (i, try await AddonClient.catalog(board.addon, board.catalog)) }
                    catch { return (i, nil) }
                }
            }
            var out: [Int: [MetaItem]?] = [:]
            for await (i, items) in group { out[i] = .some(items) }
            return out
        }
    }
}
