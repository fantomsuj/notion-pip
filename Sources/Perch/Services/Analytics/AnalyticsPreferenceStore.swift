import Foundation

/// The opt-out switch and the random install ID, kept in the user's defaults.
struct AnalyticsPreferenceStore {
    static let enabledKey = "shareAnonymousUsageData"
    static let anonymousIDKey = "analyticsAnonymousID"

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// On unless the person turned it off.
    func loadEnabled() -> Bool {
        guard defaults.object(forKey: Self.enabledKey) != nil else { return true }
        return defaults.bool(forKey: Self.enabledKey)
    }

    func saveEnabled(_ enabled: Bool) {
        defaults.set(enabled, forKey: Self.enabledKey)
    }

    /// A random UUID made on first use. It is not derived from the Mac, the
    /// user, or their Notion account.
    func anonymousID() -> String {
        if let existing = defaults.string(forKey: Self.anonymousIDKey),
           UUID(uuidString: existing) != nil
        {
            return existing
        }
        let created = UUID().uuidString.lowercased()
        defaults.set(created, forKey: Self.anonymousIDKey)
        return created
    }

    func removeAnonymousID() {
        defaults.removeObject(forKey: Self.anonymousIDKey)
    }
}
