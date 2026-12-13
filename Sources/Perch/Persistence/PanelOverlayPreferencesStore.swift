import Foundation

@MainActor
protocol PanelOverlayPreferencesPersisting: AnyObject {
    func load() -> PanelOverlayPreferences
    func save(_ preferences: PanelOverlayPreferences)
}

@MainActor
final class PanelOverlayPreferencesStore: PanelOverlayPreferencesPersisting {
    static let storageKey = "panelOverlayPreferences"

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func load() -> PanelOverlayPreferences {
        guard let data = defaults.data(forKey: Self.storageKey),
              let decoded = try? JSONDecoder().decode(PanelOverlayPreferences.self, from: data)
        else {
            return .default
        }
        return PanelOverlayPreferences(
            compactPiPModeEnabled: decoded.compactPiPModeEnabled,
            inactiveDimmingEnabled: decoded.inactiveDimmingEnabled,
            inactiveOpacity: decoded.clampedInactiveOpacity,
            ghostOpacity: decoded.clampedGhostOpacity
        )
    }

    func save(_ preferences: PanelOverlayPreferences) {
        let sanitized = PanelOverlayPreferences(
            compactPiPModeEnabled: preferences.compactPiPModeEnabled,
            inactiveDimmingEnabled: preferences.inactiveDimmingEnabled,
            inactiveOpacity: preferences.clampedInactiveOpacity,
            ghostOpacity: preferences.clampedGhostOpacity
        )
        guard let data = try? JSONEncoder().encode(sanitized) else { return }
        defaults.set(data, forKey: Self.storageKey)
    }
}
