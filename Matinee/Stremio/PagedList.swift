import Foundation
import Observation

/// A long list that grows as it's scrolled (an addon's catalog, a genre's titles): what's on screen, and
/// whether its next titles are on their way, didn't arrive, or don't exist.
@MainActor
@Observable
final class PagedList {
    private(set) var items: [MetaItem] = []
    private(set) var loading = false
    /// Nothing comes after these.
    private(set) var ended = false
    /// The next titles didn't arrive: no connection, or the addon had a problem. `loadMore` asks again.
    private(set) var failed = false

    /// The entries after the first `skip`, repeats included, or nil when the list has no more pages. A page
    /// that didn't arrive throws.
    typealias Page = @Sendable (_ skip: Int) async throws -> CatalogResponse?

    @ObservationIgnored private var page: Page?
    @ObservationIgnored private var key: String?
    /// Where the next page starts, and the titles already shown.
    @ObservationIgnored private var pager = CatalogPager()
    /// Goes up on every fresh start, so a page of an earlier choice is dropped.
    @ObservationIgnored private var generation = 0

    /// Shows the list called `key` from its start, unless it's here already: coming back to a page (closing a
    /// player, Back from a title) keeps what's on screen. `again`: from the start anyway (pull to refresh).
    func show(_ key: String, again: Bool = false, page: @escaping Page) async {
        guard again || key != self.key || items.isEmpty else { return }
        self.key = key
        self.page = page
        generation += 1
        items = []
        pager = CatalogPager()
        ended = false
        loading = false
        await loadMore()
    }

    /// The next titles, when there are any and they aren't on their way already.
    func loadMore() async {
        guard !loading, !ended, let page else { return }
        loading = true
        failed = false
        let mine = generation
        defer { if mine == generation { loading = false } }
        // A page with nothing but repeats is passed over, a few at most.
        for _ in 0..<8 {
            let sent: CatalogResponse?
            do { sent = try await page(pager.skip) } catch {
                // (Leaving the screen stops a page too: it's asked for again when the screen is back.)
                if mine == generation, !Task.isCancelled { failed = true }
                return
            }
            guard mine == generation, !Task.isCancelled else { return }
            guard let sent else { ended = true; return }
            let next = pager.add(sent.metas, received: sent.received)
            items = pager.items
            if next.ended { ended = true }
            if next.ended || !next.titles.isEmpty { return }
        }
        // Keep the advanced offset and let the user continue instead of truncating the catalog.
        failed = true
    }
}

/// Does `work` again, less and less often, until it has all its answers. For a screen's `.task`, which stops it
/// when the screen goes away.
@MainActor
func untilAnswered(_ work: () async -> Bool) async {
    var wait = 15.0
    while await !work() {
        do { try await Task.sleep(for: .seconds(wait)) } catch { return }
        wait = min(wait * 2, 600)
    }
}
