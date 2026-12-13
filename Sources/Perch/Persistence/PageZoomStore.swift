import Foundation

@MainActor
protocol PageZoomPersisting: AnyObject {
    func zoom(for key: String) -> Double
    func setZoom(_ zoom: Double, for key: String)
    func removeAll()
}

/// Persists device-local per-page zoom levels in `UserDefaults` with a bounded
/// entry count so storage never grows unbounded across browsing history.
@MainActor
final class PageZoomStore: PageZoomPersisting {
    static let storageKey = "pageZoomByDestination"
    static let maximumEntries = 100

    private struct StoredEntry: Codable, Equatable {
        let zoom: Double
        let updatedAt: TimeInterval
    }

    private let defaults: UserDefaults
    private let maximumEntries: Int
    private let clock: @MainActor () -> Date
    private var entries: [String: StoredEntry]

    init(
        defaults: UserDefaults = .standard,
        maximumEntries: Int = PageZoomStore.maximumEntries,
        clock: @escaping @MainActor () -> Date = { Date() }
    ) {
        self.defaults = defaults
        self.maximumEntries = max(1, maximumEntries)
        self.clock = clock
        entries = Self.loadEntries(from: defaults)
    }

    func zoom(for key: String) -> Double {
        guard let entry = entries[key] else {
            return PageZoomPolicy.defaultZoom
        }
        return PageZoomPolicy.clamped(entry.zoom)
    }

    func setZoom(_ zoom: Double, for key: String) {
        let clamped = PageZoomPolicy.clamped(zoom)
        if PageZoomPolicy.isDefault(clamped) {
            guard entries.removeValue(forKey: key) != nil else { return }
            persist()
            return
        }

        entries[key] = StoredEntry(
            zoom: clamped,
            updatedAt: clock().timeIntervalSinceReferenceDate
        )
        pruneIfNeeded()
        persist()
    }

    func removeAll() {
        entries.removeAll()
        defaults.removeObject(forKey: Self.storageKey)
    }

    private func pruneIfNeeded() {
        guard entries.count > maximumEntries else { return }
        let sortedKeys = entries.sorted { lhs, rhs in
            if lhs.value.updatedAt != rhs.value.updatedAt {
                return lhs.value.updatedAt > rhs.value.updatedAt
            }
            return lhs.key < rhs.key
        }
        entries = Dictionary(
            uniqueKeysWithValues: sortedKeys.prefix(maximumEntries).map { ($0.key, $0.value) }
        )
    }

    private func persist() {
        if entries.isEmpty {
            defaults.removeObject(forKey: Self.storageKey)
            return
        }
        guard let data = try? JSONEncoder().encode(entries) else { return }
        defaults.set(data, forKey: Self.storageKey)
    }

    private static func loadEntries(from defaults: UserDefaults) -> [String: StoredEntry] {
        guard let data = defaults.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode([String: StoredEntry].self, from: data)
        else {
            return [:]
        }
        var sanitized: [String: StoredEntry] = [:]
        for (key, entry) in decoded where !key.isEmpty && entry.zoom.isFinite {
            let clamped = PageZoomPolicy.clamped(entry.zoom)
            guard !PageZoomPolicy.isDefault(clamped) else { continue }
            sanitized[key] = StoredEntry(zoom: clamped, updatedAt: entry.updatedAt)
        }
        return sanitized
    }
}
