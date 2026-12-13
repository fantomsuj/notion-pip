import AppKit
import XCTest
@testable import Perch

@MainActor
final class PanelOverlayAppearanceTests: XCTestCase {
    func testPreferencesClampAndRoundTripThroughStore() throws {
        let suiteName = "PanelOverlayAppearanceTests.Store.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = PanelOverlayPreferencesStore(defaults: defaults)
        XCTAssertEqual(store.load(), .default)

        let raw = PanelOverlayPreferences(
            compactPiPModeEnabled: false,
            inactiveDimmingEnabled: true,
            inactiveOpacity: 0.05,
            ghostOpacity: 2.5
        )
        XCTAssertEqual(raw.inactiveOpacity, PanelOverlayPreferences.minimumInactiveOpacity, accuracy: 0.0001)
        XCTAssertEqual(raw.ghostOpacity, PanelOverlayPreferences.maximumGhostOpacity, accuracy: 0.0001)

        store.save(raw)
        let reloaded = PanelOverlayPreferencesStore(defaults: defaults).load()
        XCTAssertEqual(reloaded, raw)
    }

    func testAppearancePolicyCoversDimmingHoverFocusAndGhostOptionOverride() {
        var preferences = PanelOverlayPreferences(
            compactPiPModeEnabled: true,
            inactiveDimmingEnabled: true,
            inactiveOpacity: 0.70,
            ghostOpacity: 0.55
        )

        // Hidden panel always returns standard presentation.
        XCTAssertEqual(
            PanelOverlayAppearancePolicy.presentation(
                preferences: preferences,
                state: PanelOverlayState(
                    isPanelVisible: false,
                    isPanelFocused: false,
                    isPointerHoveringPanel: false,
                    isGhostModeEnabled: true
                )
            ),
            .standard
        )

        // Visible + unfocused + not hovered dims to inactiveOpacity.
        let dimmed = PanelOverlayAppearancePolicy.presentation(
            preferences: preferences,
            state: PanelOverlayState(
                isPanelVisible: true,
                isPanelFocused: false,
                isPointerHoveringPanel: false
            )
        )
        XCTAssertEqual(Double(dimmed.targetOpacity), 0.70, accuracy: 0.0001)
        XCTAssertFalse(dimmed.ignoresMouseEvents)
        XCTAssertFalse(dimmed.showsGhostIndicator)

        // Hovering snaps opacity back to 1.0 even while unfocused.
        let hovered = PanelOverlayAppearancePolicy.presentation(
            preferences: preferences,
            state: PanelOverlayState(
                isPanelVisible: true,
                isPanelFocused: false,
                isPointerHoveringPanel: true
            )
        )
        XCTAssertEqual(Double(hovered.targetOpacity), 1.0, accuracy: 0.0001)

        // Focusing snaps opacity back to 1.0.
        let focused = PanelOverlayAppearancePolicy.presentation(
            preferences: preferences,
            state: PanelOverlayState(
                isPanelVisible: true,
                isPanelFocused: true,
                isPointerHoveringPanel: false
            )
        )
        XCTAssertEqual(Double(focused.targetOpacity), 1.0, accuracy: 0.0001)

        // Disabling inactive dimming keeps unfocused panel at 1.0.
        preferences.inactiveDimmingEnabled = false
        let undimmed = PanelOverlayAppearancePolicy.presentation(
            preferences: preferences,
            state: PanelOverlayState(isPanelVisible: true)
        )
        XCTAssertEqual(Double(undimmed.targetOpacity), 1.0, accuracy: 0.0001)

        // Ghost Mode enables click-through and lowers opacity.
        let ghost = PanelOverlayAppearancePolicy.presentation(
            preferences: preferences,
            state: PanelOverlayState(
                isPanelVisible: true,
                isGhostModeEnabled: true,
                isGhostOptionOverrideActive: false
            )
        )
        XCTAssertEqual(Double(ghost.targetOpacity), 0.55, accuracy: 0.0001)
        XCTAssertTrue(ghost.ignoresMouseEvents)
        XCTAssertTrue(ghost.showsGhostIndicator)
        XCTAssertFalse(ghost.isTemporarilyEngagedFromGhost)

        // Holding Option over the ghost panel temporarily re-engages interaction.
        let ghostOverride = PanelOverlayAppearancePolicy.presentation(
            preferences: preferences,
            state: PanelOverlayState(
                isPanelVisible: true,
                isGhostModeEnabled: true,
                isGhostOptionOverrideActive: true
            )
        )
        XCTAssertEqual(Double(ghostOverride.targetOpacity), 1.0, accuracy: 0.0001)
        XCTAssertFalse(ghostOverride.ignoresMouseEvents)
        XCTAssertTrue(ghostOverride.showsGhostIndicator)
        XCTAssertTrue(ghostOverride.isTemporarilyEngagedFromGhost)

        // Option override requires Option alone and pointer inside frame.
        let frame = CGRect(x: 100, y: 100, width: 400, height: 600)
        XCTAssertTrue(
            PanelOverlayAppearancePolicy.isOptionOverrideActive(
                modifierFlags: [.option],
                pointerLocation: CGPoint(x: 200, y: 200),
                panelFrame: frame
            )
        )
        XCTAssertFalse(
            PanelOverlayAppearancePolicy.isOptionOverrideActive(
                modifierFlags: [.option, .command],
                pointerLocation: CGPoint(x: 200, y: 200),
                panelFrame: frame
            )
        )
        XCTAssertFalse(
            PanelOverlayAppearancePolicy.isOptionOverrideActive(
                modifierFlags: [.option],
                pointerLocation: CGPoint(x: 50, y: 50),
                panelFrame: frame
            )
        )
    }

    func testControllerClearsGhostModeOnHideAndOnlyPollsWhileVisibleAndGhosted() throws {
        let suiteName = "PanelOverlayAppearanceTests.Controller.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let controller = PanelOverlayAppearanceController(
            store: PanelOverlayPreferencesStore(defaults: defaults),
            ghostPollInterval: .seconds(10),
            ghostOverrideInputProvider: { ([], .zero) }
        )
        var exitInteractCount = 0
        controller.onExitGhostModeToInteract = { exitInteractCount += 1 }
        controller.panelFrameProvider = { CGRect(x: 0, y: 0, width: 420, height: 640) }

        XCTAssertFalse(controller.isGhostOverridePollingActive)

        controller.updatePanelVisibility(true)
        XCTAssertFalse(controller.isGhostOverridePollingActive)

        controller.setGhostModeEnabled(true)
        XCTAssertTrue(controller.isGhostModeEnabled)
        XCTAssertTrue(controller.isGhostOverridePollingActive)
        XCTAssertTrue(controller.presentation.ignoresMouseEvents)

        controller.evaluateGhostOptionOverride(
            modifierFlags: [.option],
            pointerLocation: CGPoint(x: 100, y: 100),
            panelFrame: CGRect(x: 0, y: 0, width: 420, height: 640)
        )
        XCTAssertTrue(controller.isGhostOptionOverrideActive)
        XCTAssertFalse(controller.presentation.ignoresMouseEvents)

        controller.exitGhostModeAndInteract()
        XCTAssertFalse(controller.isGhostModeEnabled)
        XCTAssertFalse(controller.isGhostOverridePollingActive)
        XCTAssertEqual(exitInteractCount, 1)

        // Re-enable Ghost Mode, then hide/stash the panel: Ghost Mode clears automatically.
        controller.setGhostModeEnabled(true)
        XCTAssertTrue(controller.isGhostOverridePollingActive)
        controller.updatePanelVisibility(false)
        XCTAssertFalse(controller.isGhostModeEnabled)
        XCTAssertFalse(controller.isGhostOverridePollingActive)
        XCTAssertEqual(controller.presentation, .standard)
    }

    func testCompactPiPStyleScriptScopesToTrustedNotionHostsAndMediaQuery() {
        let enableScript = NotionCompactPiPStyle.applyScript(enabled: true)
        let disableScript = NotionCompactPiPStyle.applyScript(enabled: false)

        XCTAssertTrue(enableScript.contains("window.location.protocol !== 'https:'"))
        XCTAssertTrue(enableScript.contains("www.notion.com"))
        XCTAssertTrue(enableScript.contains("max-width: 520px"))
        XCTAssertTrue(enableScript.contains("prefers-reduced-motion: reduce"))
        XCTAssertTrue(enableScript.contains(NotionCompactPiPStyle.styleElementID))
        XCTAssertTrue(enableScript.contains(NotionCompactPiPStyle.rootClassName))
        XCTAssertTrue(enableScript.contains("if (true)"))
        XCTAssertTrue(disableScript.contains("if (false)"))
    }

    func testViewMenuAndPanelWireZoomCompactLayoutAndGhostModeCommands() throws {
        let mainMenu = AppMainMenuFactory.make()
        let viewMenu = try XCTUnwrap(mainMenu.item(withTitle: "View")?.submenu)

        let zoomIn = try XCTUnwrap(viewMenu.item(withTitle: "Zoom In"))
        let zoomOut = try XCTUnwrap(viewMenu.item(withTitle: "Zoom Out"))
        let actualSize = try XCTUnwrap(viewMenu.item(withTitle: "Actual Size"))
        let compact = try XCTUnwrap(viewMenu.item(withTitle: "Compact PiP Layout"))
        let ghost = try XCTUnwrap(viewMenu.item(withTitle: "Ghost Mode"))

        XCTAssertEqual(zoomIn.keyEquivalent, "+")
        XCTAssertEqual(zoomOut.keyEquivalent, "-")
        XCTAssertEqual(actualSize.keyEquivalent, "0")
        XCTAssertEqual(ghost.keyEquivalent, "g")
        XCTAssertEqual(ghost.keyEquivalentModifierMask, [.command, .option])

        let panel = try XCTUnwrap(WindowRole.pictureInPicture.makeWindow() as? KeyCapablePiPPanel)
        for item in [zoomIn, zoomOut, actualSize, compact, ghost] {
            let action = try XCTUnwrap(item.action)
            XCTAssertTrue(panel.responds(to: action), "Panel missing responder for \(item.title)")
        }

        var zoomInCount = 0
        var zoomOutCount = 0
        var resetCount = 0
        var compactEnabled = true
        panel.canZoomProvider = { true }
        panel.currentZoomProvider = { 0.85 }
        panel.zoomInAction = { zoomInCount += 1 }
        panel.zoomOutAction = { zoomOutCount += 1 }
        panel.resetZoomAction = { resetCount += 1 }
        panel.toggleCompactPiPModeAction = { compactEnabled.toggle() }
        panel.isCompactPiPModeEnabledProvider = { compactEnabled }

        XCTAssertTrue(panel.validateMenuItem(zoomIn))
        XCTAssertTrue(panel.validateMenuItem(zoomOut))
        XCTAssertTrue(panel.validateMenuItem(actualSize))
        XCTAssertTrue(panel.validateMenuItem(compact))
        XCTAssertEqual(compact.state, .on)

        panel.perchZoomIn(nil)
        panel.perchZoomOut(nil)
        panel.perchResetZoom(nil)
        panel.perchToggleCompactPiPMode(nil)
        XCTAssertEqual(zoomInCount, 1)
        XCTAssertEqual(zoomOutCount, 1)
        XCTAssertEqual(resetCount, 1)
        XCTAssertFalse(compactEnabled)

        // Overlay presentation updates alphaValue and ignoresMouseEvents on the panel.
        panel.applyOverlayPresentation(
            PanelOverlayPresentation(
                targetOpacity: 0.60,
                ignoresMouseEvents: true,
                showsGhostIndicator: true,
                isTemporarilyEngagedFromGhost: false
            ),
            animated: false
        )
        XCTAssertEqual(Double(panel.alphaValue), 0.60, accuracy: 0.0001)
        XCTAssertTrue(panel.ignoresMouseEvents)

        panel.applyOverlayPresentation(.standard, animated: false)
        XCTAssertEqual(Double(panel.alphaValue), 1.0, accuracy: 0.0001)
        XCTAssertFalse(panel.ignoresMouseEvents)
    }

    func testCommandMenuFactoryIncludesOverlayItemsOnlyWhenControllerIsProvided() throws {
        let suiteName = "PanelOverlayAppearanceTests.Menu.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let controller = PanelOverlayAppearanceController(
            store: PanelOverlayPreferencesStore(defaults: defaults)
        )
        controller.updatePanelVisibility(true)
        controller.setGhostModeEnabled(true)

        let menuWithOverlay = AppKitCommandMenuFactory.makeStatusItemMenu(
            commandModel: .noOp,
            contextualCommand: .stash,
            overlayAppearanceController: controller
        )
        let compactItem = try XCTUnwrap(menuWithOverlay.item(withTitle: "Compact PiP Layout"))
        let ghostItem = try XCTUnwrap(menuWithOverlay.item(withTitle: "Ghost Mode"))
        XCTAssertEqual(compactItem.state, .on)
        XCTAssertEqual(ghostItem.state, .on)
        XCTAssertTrue(ghostItem.isEnabled)
        XCTAssertEqual(
            ghostItem.representedObject as? String,
            AppKitCommandMenuFactory.toggleGhostModeMarker
        )
    }
}
