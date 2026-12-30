/// The value-semantic rules for the collection of pages retained by the app.
struct PageWorkingSetPolicy: Sendable {
    static let defaultHotWebViewPoolLimit = 3
    static let standard = PageWorkingSetPolicy(
        recentLimit: 7,
        hotWebViewPoolLimit: defaultHotWebViewPoolLimit
    )

    let recentLimit: Int
    let hotWebViewPoolLimit: Int

    init(
        recentLimit: Int,
        hotWebViewPoolLimit: Int = PageWorkingSetPolicy.defaultHotWebViewPoolLimit
    ) {
        self.recentLimit = recentLimit
        self.hotWebViewPoolLimit = max(1, hotWebViewPoolLimit)
    }

    func canonicalID(_ pageID: String) -> String {
        pageID.lowercased()
    }

    func orderedUnique(_ pages: [StoredPageSnapshot]) -> [StoredPageSnapshot] {
        var seen: Set<String> = []
        return pages
            .sorted {
                if $0.timestamp != $1.timestamp { return $0.timestamp > $1.timestamp }
                return canonicalID($0.pageID) < canonicalID($1.pageID)
            }
            .filter { seen.insert(canonicalID($0.pageID)).inserted }
    }

    func recentPages(from pages: [StoredPageSnapshot]) -> [StoredPageSnapshot] {
        Array(orderedUnique(pages).prefix(recentLimit))
    }

    /// The active page is kept even without a recent row. An upgraded store can
    /// open on a page that was only ever saved as a favorite.
    func retainedRestorationIDs(
        activePage: StoredPageSnapshot?,
        recentPages: [StoredPageSnapshot]
    ) -> Set<String> {
        Set(([activePage].compactMap { $0 } + recentPages).map { canonicalID($0.pageID) })
    }

    /// The most recently visited pages, which qualify for the hot live
    /// `WKWebView` LRU pool.
    func hotWebViewPoolIDs(recentPages: [StoredPageSnapshot]) -> Set<String> {
        Set(
            orderedUnique(recentPages)
                .prefix(hotWebViewPoolLimit)
                .map { canonicalID($0.pageID) }
        )
    }

    /// Returns the least-recently-used non-active pooled page ID to evict first
    /// when the hot pool is over capacity or under memory pressure.
    func nextEvictableHotWebViewID(
        from pooledPageIDsInLRUOrder: [String],
        activePageID: String?
    ) -> String? {
        let canonicalActive = activePageID.map(canonicalID)
        return pooledPageIDsInLRUOrder.first { candidate in
            guard let canonicalActive else { return true }
            return canonicalID(candidate) != canonicalActive
        }
    }
}
