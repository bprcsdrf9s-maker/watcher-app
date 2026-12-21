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

    typealias Board = (addon: AddonDescriptor, catalog: ManifestCatalog)

    func load(_ boards: [Board], force: Bool = false) async {
        let key = boards.map { $0.addon.transportUrl + $0.catalog.id + $0.catalog.type }.joined()
        guard force || key != loadedKey, !boards.isEmpty else { return }
        loadedKey = key
        loading = rows.isEmpty
        let results = await fetch(boards)
        // Home was left before this finished: don't keep empty rows; load again when it's back.
        if Task.isCancelled {
            if loadedKey == key { loadedKey = "" }
            loading = false
            return
        }
        rows = boards.enumerated().compactMap { i, board in
            guard let items = results[i] ?? nil, !items.isEmpty else { return nil }
            return Row(addon: board.addon, catalog: board.catalog, items: items)
        }
        failures = boards.indices.filter { i in
            if case .some(.none) = results[i] { return true }
            return false
        }.count
        answered = true
        loading = false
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
