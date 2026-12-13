import AppKit
import Combine
import Foundation

/// Coordinates Compact PiP CSS, inactive panel dimming, and click-through Ghost
/// Mode while keeping zero background polling whenever Ghost Mode is inactive.
@MainActor
final class PanelOverlayAppearanceController: ObservableObject {
    typealias GhostOverrideInputProvider = @MainActor () -> (
        modifierFlags: NSEvent.ModifierFlags,
        pointerLocation: CGPoint
    )

    static let defaultGhostPollInterval: Duration = .milliseconds(60)

    @Published private(set) var preferences: PanelOverlayPreferences
    @Published private(set) var isGhostModeEnabled = false
    @Published private(set) var isGhostOptionOverrideActive = false
    @Published private(set) var presentation: PanelOverlayPresentation = .standard

    var onPresentationChange: (@MainActor (PanelOverlayPresentation, Bool) -> Void)?
    var onCompactPiPModeChange: (@MainActor (Bool) -> Void)?
    var onExitGhostModeToInteract: (@MainActor () -> Void)?
    var panelFrameProvider: (@MainActor () -> CGRect)?

    private let store: any PanelOverlayPreferencesPersisting
    private let ghostPollInterval: Duration
    private let ghostOverrideInputProvider: GhostOverrideInputProvider
    private var state = PanelOverlayState()
    private var ghostOverridePollTask: Task<Void, Never>?

    init(
        store: any PanelOverlayPreferencesPersisting = PanelOverlayPreferencesStore(),
        ghostPollInterval: Duration = PanelOverlayAppearanceController.defaultGhostPollInterval,
        ghostOverrideInputProvider: @escaping GhostOverrideInputProvider = {
            (NSEvent.modifierFlags, NSEvent.mouseLocation)
        }
    ) {
        self.store = store
        self.ghostPollInterval = ghostPollInterval
        self.ghostOverrideInputProvider = ghostOverrideInputProvider
        preferences = store.load()
        presentation = PanelOverlayAppearancePolicy.presentation(
            preferences: preferences,
            state: state
        )
    }

    isolated deinit {
        ghostOverridePollTask?.cancel()
    }

    var isPanelVisible: Bool {
        state.isPanelVisible
    }

    var isGhostOverridePollingActive: Bool {
        ghostOverridePollTask != nil
    }

    func setCompactPiPModeEnabled(_ enabled: Bool) {
        guard preferences.compactPiPModeEnabled != enabled else { return }
        preferences.compactPiPModeEnabled = enabled
        store.save(preferences)
        onCompactPiPModeChange?(enabled)
    }

    func toggleCompactPiPMode() {
        setCompactPiPModeEnabled(!preferences.compactPiPModeEnabled)
    }

    func setInactiveDimmingEnabled(_ enabled: Bool) {
        guard preferences.inactiveDimmingEnabled != enabled else { return }
        preferences.inactiveDimmingEnabled = enabled
        store.save(preferences)
        recomputePresentation(animated: true)
    }

    func setInactiveOpacity(_ opacity: Double) {
        let clamped = PanelOverlayPreferences.clampInactiveOpacity(opacity)
        guard abs(preferences.inactiveOpacity - clamped) > 0.0001 else { return }
        preferences.inactiveOpacity = clamped
        store.save(preferences)
        recomputePresentation(animated: false)
    }

    func setGhostOpacity(_ opacity: Double) {
        let clamped = PanelOverlayPreferences.clampGhostOpacity(opacity)
        guard abs(preferences.ghostOpacity - clamped) > 0.0001 else { return }
        preferences.ghostOpacity = clamped
        store.save(preferences)
        recomputePresentation(animated: false)
    }

    func setGhostModeEnabled(_ enabled: Bool, focusOnExit: Bool = false) {
        guard state.isGhostModeEnabled != enabled else { return }
        state.isGhostModeEnabled = enabled
        if !enabled {
            state.isGhostOptionOverrideActive = false
            isGhostOptionOverrideActive = false
        }
        isGhostModeEnabled = enabled
        syncGhostOverridePolling()
        recomputePresentation(animated: true)
        if !enabled, focusOnExit, state.isPanelVisible {
            onExitGhostModeToInteract?()
        }
    }

    func toggleGhostMode() {
        setGhostModeEnabled(!state.isGhostModeEnabled, focusOnExit: true)
    }

    func exitGhostModeAndInteract() {
        setGhostModeEnabled(false, focusOnExit: true)
    }

    func updatePanelVisibility(_ isVisible: Bool) {
        guard state.isPanelVisible != isVisible else { return }
        state.isPanelVisible = isVisible
        if !isVisible {
            state.isPointerHoveringPanel = false
            state.isPanelFocused = false
            // Always clear Ghost Mode when stashing or hiding so restoring the
            // panel later never surprises the user with a click-through window.
            if state.isGhostModeEnabled {
                state.isGhostModeEnabled = false
                isGhostModeEnabled = false
            }
            if state.isGhostOptionOverrideActive {
                state.isGhostOptionOverrideActive = false
                isGhostOptionOverrideActive = false
            }
        }
        syncGhostOverridePolling()
        recomputePresentation(animated: false)
    }

    func updatePanelFocus(_ isFocused: Bool) {
        guard state.isPanelFocused != isFocused else { return }
        state.isPanelFocused = isFocused
        recomputePresentation(animated: true)
    }

    func updatePointerHovering(_ isHovering: Bool) {
        guard state.isPointerHoveringPanel != isHovering else { return }
        state.isPointerHoveringPanel = isHovering
        recomputePresentation(animated: true)
    }

    /// Evaluates whether holding Option over the ghosted panel should
    /// temporarily restore mouse interaction and full opacity.
    func evaluateGhostOptionOverride(
        modifierFlags: NSEvent.ModifierFlags,
        pointerLocation: CGPoint,
        panelFrame: CGRect
    ) {
        let active = state.isPanelVisible
            && state.isGhostModeEnabled
            && PanelOverlayAppearancePolicy.isOptionOverrideActive(
                modifierFlags: modifierFlags,
                pointerLocation: pointerLocation,
                panelFrame: panelFrame
            )
        guard state.isGhostOptionOverrideActive != active else { return }
        state.isGhostOptionOverrideActive = active
        isGhostOptionOverrideActive = active
        recomputePresentation(animated: true)
    }

    func publishCurrentState() {
        onCompactPiPModeChange?(preferences.compactPiPModeEnabled)
        onPresentationChange?(presentation, false)
    }

    private func recomputePresentation(animated: Bool) {
        let next = PanelOverlayAppearancePolicy.presentation(
            preferences: preferences,
            state: state
        )
        guard next != presentation else { return }
        presentation = next
        onPresentationChange?(next, animated)
    }

    private func syncGhostOverridePolling() {
        let shouldPoll = PanelOverlayAppearancePolicy.shouldPollGhostOptionOverride(
            isPanelVisible: state.isPanelVisible,
            isGhostModeEnabled: state.isGhostModeEnabled
        )
        if shouldPoll {
            guard ghostOverridePollTask == nil else { return }
            let interval = ghostPollInterval
            ghostOverridePollTask = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    guard let self else { return }
                    let input = self.ghostOverrideInputProvider()
                    let frame = self.panelFrameProvider?() ?? .zero
                    self.evaluateGhostOptionOverride(
                        modifierFlags: input.modifierFlags,
                        pointerLocation: input.pointerLocation,
                        panelFrame: frame
                    )
                    try? await Task.sleep(for: interval)
                }
            }
        } else {
            ghostOverridePollTask?.cancel()
            ghostOverridePollTask = nil
        }
    }
}
