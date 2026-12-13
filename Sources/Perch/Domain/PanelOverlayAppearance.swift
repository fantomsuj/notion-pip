import AppKit
import CoreGraphics
import Foundation

/// User-configured appearance preferences for keeping Perch visible as a calm
/// reference overlay while working in other apps.
struct PanelOverlayPreferences: Codable, Equatable, Sendable {
    static let defaultInactiveOpacity: Double = 0.72
    static let minimumInactiveOpacity: Double = 0.35
    static let maximumInactiveOpacity: Double = 0.95

    static let defaultGhostOpacity: Double = 0.62
    static let minimumGhostOpacity: Double = 0.25
    static let maximumGhostOpacity: Double = 0.90

    var compactPiPModeEnabled: Bool
    var inactiveDimmingEnabled: Bool
    var inactiveOpacity: Double
    var ghostOpacity: Double

    static let `default` = PanelOverlayPreferences(
        compactPiPModeEnabled: true,
        inactiveDimmingEnabled: false,
        inactiveOpacity: defaultInactiveOpacity,
        ghostOpacity: defaultGhostOpacity
    )

    init(
        compactPiPModeEnabled: Bool = true,
        inactiveDimmingEnabled: Bool = false,
        inactiveOpacity: Double = defaultInactiveOpacity,
        ghostOpacity: Double = defaultGhostOpacity
    ) {
        self.compactPiPModeEnabled = compactPiPModeEnabled
        self.inactiveDimmingEnabled = inactiveDimmingEnabled
        self.inactiveOpacity = Self.clampInactiveOpacity(inactiveOpacity)
        self.ghostOpacity = Self.clampGhostOpacity(ghostOpacity)
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        compactPiPModeEnabled = try container.decodeIfPresent(
            Bool.self,
            forKey: .compactPiPModeEnabled
        ) ?? true
        inactiveDimmingEnabled = try container.decodeIfPresent(
            Bool.self,
            forKey: .inactiveDimmingEnabled
        ) ?? false
        let rawInactive = try container.decodeIfPresent(
            Double.self,
            forKey: .inactiveOpacity
        ) ?? Self.defaultInactiveOpacity
        let rawGhost = try container.decodeIfPresent(
            Double.self,
            forKey: .ghostOpacity
        ) ?? Self.defaultGhostOpacity
        inactiveOpacity = Self.clampInactiveOpacity(rawInactive)
        ghostOpacity = Self.clampGhostOpacity(rawGhost)
    }

    var clampedInactiveOpacity: Double {
        Self.clampInactiveOpacity(inactiveOpacity)
    }

    var clampedGhostOpacity: Double {
        Self.clampGhostOpacity(ghostOpacity)
    }

    static func clampInactiveOpacity(_ value: Double) -> Double {
        guard value.isFinite else { return defaultInactiveOpacity }
        return min(maximumInactiveOpacity, max(minimumInactiveOpacity, value))
    }

    static func clampGhostOpacity(_ value: Double) -> Double {
        guard value.isFinite else { return defaultGhostOpacity }
        return min(maximumGhostOpacity, max(minimumGhostOpacity, value))
    }

    static func percentageLabel(for opacity: Double) -> String {
        guard opacity.isFinite else { return "100%" }
        return "\(Int((min(1, max(0, opacity)) * 100).rounded()))%"
    }
}

/// Live interaction signals feeding ``PanelOverlayAppearancePolicy``.
struct PanelOverlayState: Equatable, Sendable {
    var isPanelVisible: Bool = false
    var isPanelFocused: Bool = false
    var isPointerHoveringPanel: Bool = false
    var isGhostModeEnabled: Bool = false
    var isGhostOptionOverrideActive: Bool = false
}

/// Resolved native panel presentation derived from preferences and live state.
struct PanelOverlayPresentation: Equatable, Sendable {
    let targetOpacity: CGFloat
    let ignoresMouseEvents: Bool
    let showsGhostIndicator: Bool
    let isTemporarilyEngagedFromGhost: Bool

    static let standard = PanelOverlayPresentation(
        targetOpacity: 1,
        ignoresMouseEvents: false,
        showsGhostIndicator: false,
        isTemporarilyEngagedFromGhost: false
    )
}

/// Pure policy mapping overlay preferences and interaction state to panel
/// opacity and click-through behavior.
enum PanelOverlayAppearancePolicy: Sendable {
    static func presentation(
        preferences: PanelOverlayPreferences,
        state: PanelOverlayState
    ) -> PanelOverlayPresentation {
        guard state.isPanelVisible else {
            return .standard
        }

        if state.isGhostModeEnabled {
            if state.isGhostOptionOverrideActive {
                return PanelOverlayPresentation(
                    targetOpacity: 1,
                    ignoresMouseEvents: false,
                    showsGhostIndicator: true,
                    isTemporarilyEngagedFromGhost: true
                )
            }
            return PanelOverlayPresentation(
                targetOpacity: CGFloat(preferences.clampedGhostOpacity),
                ignoresMouseEvents: true,
                showsGhostIndicator: true,
                isTemporarilyEngagedFromGhost: false
            )
        }

        let shouldDim = preferences.inactiveDimmingEnabled
            && !state.isPanelFocused
            && !state.isPointerHoveringPanel
        let opacity: CGFloat = shouldDim
            ? CGFloat(preferences.clampedInactiveOpacity)
            : 1

        return PanelOverlayPresentation(
            targetOpacity: opacity,
            ignoresMouseEvents: false,
            showsGhostIndicator: false,
            isTemporarilyEngagedFromGhost: false
        )
    }

    static func shouldPollGhostOptionOverride(
        isPanelVisible: Bool,
        isGhostModeEnabled: Bool
    ) -> Bool {
        isPanelVisible && isGhostModeEnabled
    }

    /// Re-engages a click-through ghost panel when the user holds Option alone
    /// while pointing inside the panel frame.
    static func isOptionOverrideActive(
        modifierFlags: NSEvent.ModifierFlags,
        pointerLocation: CGPoint,
        panelFrame: CGRect
    ) -> Bool {
        let relevant = modifierFlags.intersection([.option, .command, .control, .shift])
        guard relevant == .option else { return false }
        guard !panelFrame.isEmpty else { return false }
        return panelFrame.contains(pointerLocation)
    }
}
