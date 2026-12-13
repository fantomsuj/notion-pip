import Foundation
import XCTest
@testable import Perch

@MainActor
final class RuntimeActivationAndMenuBarTests: XCTestCase {
    func testEdgeHandleDropReplacesStashedPageThroughUnifiedActivationPath() async throws {
        let panel = RuntimePanelCoordinator()
        let repository = RuntimePinnedPageRepository()
        let runtime = makeRuntime(panel: panel, pageRepository: repository)
        let currentPage = try makePage(id: firstPageID, title: "Roadmap")
        let droppedPage = try makePage(id: secondPageID, title: "Design System")
        runtime.activate(page: currentPage, source: .typedURL)
        try await repository.waitUntilSaveCount(1)
        panel.simulateStashedState()

        runtime.activate(page: droppedPage, source: .edgeHandleDrop)
        try await repository.waitUntilSaveCount(2)

        XCTAssertEqual(runtime.activePage, droppedPage)
        XCTAssertEqual(runtime.lastActivationSource, .edgeHandleDrop)
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(panel.currentPage, droppedPage)
        XCTAssertEqual(panel.shownPages, [currentPage])
        XCTAssertEqual(panel.replacedPages, [droppedPage])
    }

    func testRecentShelfSelectionUsesRestorationAndUnifiedActivationPath() async throws {
        let panel = RuntimePanelCoordinator()
        let repository = RuntimePinnedPageRepository()
        let runtime = makeRuntime(panel: panel, pageRepository: repository)
        let page = try makePage(id: secondPageID, title: "Design-system")
        let restoration = try DurablePageRestoration(
            pageID: page.pageID,
            validatingLastURL: page.canonicalURL,
            scrollX: 0,
            scrollY: 620,
            scrollProgress: 0.62,
            updatedAt: Date(timeIntervalSince1970: 10_000)
        )

        runtime.activateRecentPage(
            .activate(page: page, restoration: restoration)
        )
        try await repository.waitUntilSaveCount(1)

        XCTAssertEqual(panel.currentPage, page)
        XCTAssertEqual(panel.lastRestoration, restoration)
        XCTAssertEqual(runtime.lastActivationSource, .pageSwitcher)
    }

    func testPageSwitcherActivationUsesUnifiedRuntimePathAndSource() async throws {
        let panel = RuntimePanelCoordinator()
        let repository = RuntimePinnedPageRepository()
        let runtime = makeRuntime(panel: panel, pageRepository: repository)
        let page = try makePage(id: firstPageID, title: "Switcher")

        runtime.activate(page: page, source: .pageSwitcher)
        try await repository.waitUntilSaveCount(1)

        XCTAssertEqual(panel.currentPage, page)
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(runtime.activePage, page)
        XCTAssertEqual(runtime.lastActivationSource, .pageSwitcher)
        let savedPageIDs = await repository.savedPageIDs()
        XCTAssertEqual(savedPageIDs, [page.pageID])
    }

    func testTypedURLActivationUsesUnifiedRuntimePath() {
        let panel = RuntimePanelCoordinator()
        let runtime = makeRuntime(panel: panel)

        runtime.pageURLText = "https://www.notion.so/Roadmap-\(firstPageID)"
        runtime.validatePageURL()

        XCTAssertEqual(runtime.activePage?.pageID, firstPageID)
        XCTAssertEqual(runtime.lastActivationSource, .typedURL)
        XCTAssertEqual(panel.shownPages.map(\.pageID), [firstPageID])
    }

    func testShortcutRestoresStashedPinnedPanelWithoutRepinningOrReadingPasteboard() throws {
        let panel = RuntimePanelCoordinator()
        let shortcut = RuntimeShortcutRegistrar()
        let pasteboard = RuntimePasteboard(
            value: "https://www.notion.so/Notes-\(secondPageID)"
        )
        let runtime = makeRuntime(
            panel: panel,
            pasteboard: pasteboard,
            shortcutRegistrar: shortcut
        )
        let page = try makePage(id: firstPageID, title: "Roadmap")
        runtime.activate(page: page, source: .typedURL)
        panel.simulateStashedState()
        runtime.start()

        shortcut.handler?()

        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(panel.currentPage, page)
        XCTAssertEqual(panel.shownPages.map(\.pageID), [firstPageID])
        XCTAssertEqual(pasteboard.readCount, 0)
    }

    func testShortcutStashesVisiblePinnedPanel() throws {
        let panel = RuntimePanelCoordinator()
        let shortcut = RuntimeShortcutRegistrar()
        let pasteboard = RuntimePasteboard(value: nil)
        let runtime = makeRuntime(
            panel: panel,
            pasteboard: pasteboard,
            shortcutRegistrar: shortcut
        )
        let page = try makePage(id: firstPageID, title: "Roadmap")
        runtime.activate(page: page, source: .typedURL)
        runtime.start()

        shortcut.handler?()

        XCTAssertFalse(panel.isVisible)
        XCTAssertTrue(panel.isStashed)
        XCTAssertEqual(panel.currentPage, page)
        XCTAssertEqual(panel.shownPages.map(\.pageID), [firstPageID])
        XCTAssertEqual(pasteboard.readCount, 0)
    }

    func testShortcutCollapsesExpandedPiPBeforeStashingIt() throws {
        let panel = RuntimePanelCoordinator()
        let shortcut = RuntimeShortcutRegistrar()
        let runtime = makeRuntime(panel: panel, shortcutRegistrar: shortcut)
        runtime.activate(
            page: try makePage(id: firstPageID, title: "Roadmap"),
            source: .typedURL
        )
        panel.simulateExpandedState()
        runtime.start()

        shortcut.handler?()

        XCTAssertEqual(panel.globalShortcutActionCount, 1)
        XCTAssertTrue(panel.isVisible)
        XCTAssertFalse(panel.isStashed)
    }

    func testShortcutRestoresStashedPinnedPanelWithoutRepinning() throws {
        let panel = RuntimePanelCoordinator()
        let shortcut = RuntimeShortcutRegistrar()
        let runtime = makeRuntime(panel: panel, shortcutRegistrar: shortcut)
        let page = try makePage(id: firstPageID, title: "Roadmap")
        runtime.activate(page: page, source: .typedURL)
        runtime.start()
        shortcut.handler?()

        shortcut.handler?()

        XCTAssertTrue(panel.isVisible)
        XCTAssertFalse(panel.isStashed)
        XCTAssertEqual(panel.currentPage, page)
        XCTAssertEqual(panel.shownPages, [page])
    }

    func testShortcutPresentsSettingsAndFocusesURLInputWhenNoPageIsAvailable() {
        let panel = RuntimePanelCoordinator()
        let shortcut = RuntimeShortcutRegistrar()
        let pasteboard = RuntimePasteboard(value: nil)
        let settings = RuntimeSettingsWindowPresenter()
        let runtime = makeRuntime(
            panel: panel,
            pasteboard: pasteboard,
            shortcutRegistrar: shortcut
        )
        runtime.bind(settingsWindowPresenter: settings)
        runtime.start()

        shortcut.handler?()

        XCTAssertEqual(settings.showCount, 1)
        XCTAssertEqual(runtime.pageURLFocusRequest, 1)
        XCTAssertEqual(pasteboard.readCount, 0)
        XCTAssertNil(panel.currentPage)
        XCTAssertFalse(panel.isVisible)
    }

    func testShortcutRegistrationFailurePublishesHealthAndRetryClearsIt() {
        let shortcut = RuntimeShortcutRegistrar(failuresRemaining: 1)
        let runtime = makeRuntime(
            panel: RuntimePanelCoordinator(),
            shortcutRegistrar: shortcut
        )

        runtime.start()

        XCTAssertTrue(runtime.serviceHealth.issues.contains(.globalShortcutUnavailable))

        runtime.retryRecovery(for: .globalShortcutUnavailable)

        XCTAssertFalse(runtime.serviceHealth.issues.contains(.globalShortcutUnavailable))
        XCTAssertNotNil(shortcut.handler)
    }

    func testShortcutFailureForcesHiddenMenuBarIconWithoutChangingSavedPreference() throws {
        let suiteName = "RuntimeMenuBarPreferenceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        let preferenceStore = MenuBarIconPreferenceStore(defaults: defaults)
        preferenceStore.save(false)
        let shortcut = RuntimeShortcutRegistrar(failuresRemaining: 1)
        let runtime = makeRuntime(
            panel: RuntimePanelCoordinator(),
            shortcutRegistrar: shortcut,
            menuBarIconPreferenceStore: preferenceStore
        )

        runtime.start()

        XCTAssertFalse(runtime.savedMenuBarIconVisibility)
        XCTAssertTrue(runtime.effectiveMenuBarIconVisibility)
        XCTAssertTrue(runtime.isMenuBarIconVisibilityForced)
        XCTAssertFalse(preferenceStore.load())

        runtime.retryRecovery(for: .globalShortcutUnavailable)

        XCTAssertFalse(runtime.savedMenuBarIconVisibility)
        XCTAssertFalse(runtime.effectiveMenuBarIconVisibility)
        XCTAssertFalse(runtime.isMenuBarIconVisibilityForced)
        XCTAssertFalse(preferenceStore.load())
    }

    func testInitialPersistentStoreFailureIsPublished() {
        let runtime = makeRuntime(
            panel: RuntimePanelCoordinator(),
            initialServiceHealth: ServiceHealthState(
                issues: [.persistentStoreUnavailable]
            )
        )

        XCTAssertEqual(runtime.serviceHealth.issues, [.persistentStoreUnavailable])
        XCTAssertFalse(runtime.serviceHealth.isHealthy)
    }

    func testPersistentStoreRecoveryActionReopensRecoveryOptions() {
        let runtime = makeRuntime(
            panel: RuntimePanelCoordinator(),
            initialServiceHealth: ServiceHealthState(
                issues: [.persistentStoreUnavailable]
            )
        )
        var presentationCount = 0
        runtime.bindPersistentStoreRecoveryAction {
            presentationCount += 1
        }

        runtime.retryRecovery(for: .persistentStoreUnavailable)

        XCTAssertEqual(presentationCount, 1)
        XCTAssertEqual(runtime.serviceHealth.issues, [.persistentStoreUnavailable])
    }

    func testExternalRouteActivationUsesUnifiedRuntimePath() throws {
        let panel = RuntimePanelCoordinator()
        let runtime = makeRuntime(panel: panel)
        let route = try XCTUnwrap(
            URL(
                string: """
                perch://pin?url=https%3A%2F%2Fwww.notion.so%2F\(firstPageID)\
                &source=chrome-extension
                """
            )
        )

        runtime.handleOpenURLs([route])

        XCTAssertEqual(runtime.activePage?.pageID, firstPageID)
        XCTAssertEqual(
            runtime.lastActivationSource,
            .externalRoute(.chromeExtension)
        )
        XCTAssertEqual(panel.shownPages.map(\.pageID), [firstPageID])
    }

    func testEmbeddedWebSessionPageUsesUnifiedRuntimePath() throws {
        let panel = RuntimePanelCoordinator()
        let runtime = makeRuntime(panel: panel)
        let first = try makePage(id: firstPageID, title: "Roadmap")
        let created = try makePage(id: secondPageID, title: "New Page")
        runtime.activate(page: first, source: .typedURL)

        runtime.activate(page: created, source: .notionWebSession)

        XCTAssertEqual(runtime.activePage, created)
        XCTAssertEqual(runtime.lastActivationSource, .notionWebSession)
        XCTAssertEqual(panel.replacedPages, [created])
    }

    func testStatusMenuContextActionWithoutCurrentPageShowsSettings() {
        let panel = RuntimePanelCoordinator()
        let settings = RuntimeSettingsWindowPresenter()
        let runtime = AppRuntime(
            panelCoordinator: panel,
            pasteboard: RuntimePasteboard(value: nil),
            shortcutRegistrar: RuntimeShortcutRegistrar()
        )
        runtime.bind(settingsWindowPresenter: settings)

        runtime.performStatusMenuContextCommand(.openSettings)

        XCTAssertEqual(settings.showCount, 1)
        XCTAssertEqual(runtime.pageURLFocusRequest, 1)
        XCTAssertFalse(panel.isVisible)
    }

    func testMenuBarActivationWithoutCurrentPageShowsSettingsAndFocusesPageURL() {
        let panel = RuntimePanelCoordinator()
        let settings = RuntimeSettingsWindowPresenter()
        let runtime = AppRuntime(
            panelCoordinator: panel,
            pasteboard: RuntimePasteboard(value: nil),
            shortcutRegistrar: RuntimeShortcutRegistrar()
        )
        runtime.bind(settingsWindowPresenter: settings)

        runtime.handleMenuBarActivation()

        XCTAssertEqual(settings.showCount, 1)
        XCTAssertEqual(runtime.pageURLFocusRequest, 1)
        XCTAssertFalse(panel.isVisible)
    }

    func testStatusMenuContextActionRestoresStashedPanelWithoutRepinning() throws {
        let panel = RuntimePanelCoordinator()
        let runtime = makeRuntime(panel: panel)
        let page = try makePage(id: firstPageID, title: "Roadmap")
        runtime.activate(page: page, source: .typedURL)
        panel.simulateStashedState()

        runtime.performStatusMenuContextCommand(.show)

        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(panel.shownPages.map(\.pageID), [firstPageID])
    }

    func testStatusMenuContextActionStashesVisibleCurrentPanel() throws {
        let panel = RuntimePanelCoordinator()
        let runtime = makeRuntime(panel: panel)
        let page = try makePage(id: firstPageID, title: "Roadmap")
        runtime.activate(page: page, source: .typedURL)

        runtime.performStatusMenuContextCommand(.stash)

        XCTAssertFalse(panel.isVisible)
        XCTAssertTrue(panel.isStashed)
        XCTAssertEqual(panel.currentPage, page)
    }

    func testCapturedOpenSettingsCommandStillOpensSettingsAfterPageActivation() throws {
        let panel = RuntimePanelCoordinator()
        let settings = RuntimeSettingsWindowPresenter()
        let runtime = makeRuntime(panel: panel)
        runtime.bind(settingsWindowPresenter: settings)
        runtime.activate(
            page: try makePage(id: firstPageID, title: "Roadmap"),
            source: .typedURL
        )

        runtime.performStatusMenuContextCommand(.openSettings)

        XCTAssertEqual(settings.showCount, 1)
        XCTAssertTrue(panel.isVisible)
    }

    func testCapturedStashCommandDoesNotRestorePanelIfStateChangedWhileMenuWasOpen() throws {
        let panel = RuntimePanelCoordinator()
        let runtime = makeRuntime(panel: panel)
        runtime.activate(
            page: try makePage(id: firstPageID, title: "Roadmap"),
            source: .typedURL
        )
        panel.simulateStashedState()

        runtime.performStatusMenuContextCommand(.stash)

        XCTAssertFalse(panel.isVisible)
        XCTAssertTrue(panel.isStashed)
    }

    func testShortcutToggleCapturesAndRestoresFocusOnStash() throws {
        let panel = RuntimePanelCoordinator()
        let shortcut = RuntimeShortcutRegistrar()
        let focus = RuntimePeekFocusRestorer()
        let runtime = makeRuntime(
            panel: panel,
            shortcutRegistrar: shortcut,
            peekFocusRestorer: focus
        )
        let page = try makePage(id: firstPageID, title: "Roadmap")
        runtime.activate(page: page, source: .typedURL)
        panel.simulateStashedState()
        runtime.start()
        let clearsBeforeToggle = focus.clearReturnTargetCount

        shortcut.handler?()
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(focus.captureReturnTargetCount, 1)
        XCTAssertEqual(focus.restoreReturnTargetCount, 0)

        shortcut.handler?()
        XCTAssertTrue(panel.isStashed)
        XCTAssertEqual(focus.restoreReturnTargetCount, 1)
        XCTAssertEqual(focus.clearReturnTargetCount, clearsBeforeToggle)
    }

    func testShortcutCollapsingExpandedPanelDoesNotRestoreFocusUntilSecondStash() throws {
        let panel = RuntimePanelCoordinator()
        let shortcut = RuntimeShortcutRegistrar()
        let focus = RuntimePeekFocusRestorer()
        let runtime = makeRuntime(
            panel: panel,
            shortcutRegistrar: shortcut,
            peekFocusRestorer: focus
        )
        runtime.activate(
            page: try makePage(id: firstPageID, title: "Roadmap"),
            source: .typedURL
        )
        panel.simulateStashedState()
        runtime.start()

        shortcut.handler?()
        panel.simulateExpandedState()

        shortcut.handler?()
        XCTAssertTrue(panel.isVisible)
        XCTAssertFalse(panel.isExpanded)
        XCTAssertEqual(focus.restoreReturnTargetCount, 0)

        shortcut.handler?()
        XCTAssertTrue(panel.isStashed)
        XCTAssertEqual(focus.restoreReturnTargetCount, 1)
    }

    func testExternalStashClearsCapturedReturnTarget() throws {
        let panel = RuntimePanelCoordinator()
        let shortcut = RuntimeShortcutRegistrar()
        let focus = RuntimePeekFocusRestorer()
        let runtime = makeRuntime(
            panel: panel,
            shortcutRegistrar: shortcut,
            peekFocusRestorer: focus
        )
        runtime.activate(
            page: try makePage(id: firstPageID, title: "Roadmap"),
            source: .typedURL
        )
        panel.simulateStashedState()
        runtime.start()
        let clearsBeforeSummon = focus.clearReturnTargetCount

        shortcut.handler?()
        XCTAssertEqual(focus.captureReturnTargetCount, 1)

        panel.simulateStashedState()
        XCTAssertEqual(focus.clearReturnTargetCount, clearsBeforeSummon + 1)
        XCTAssertEqual(focus.restoreReturnTargetCount, 0)
    }

    func testMenuBarToggleCapturesAndRestoresFocusOnStash() throws {
        let panel = RuntimePanelCoordinator()
        let focus = RuntimePeekFocusRestorer()
        let runtime = makeRuntime(
            panel: panel,
            peekFocusRestorer: focus
        )
        runtime.activate(
            page: try makePage(id: firstPageID, title: "Roadmap"),
            source: .typedURL
        )
        panel.simulateStashedState()

        runtime.handleMenuBarActivation()
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(focus.captureReturnTargetCount, 1)
        XCTAssertEqual(focus.restoreReturnTargetCount, 0)

        runtime.handleMenuBarActivation()
        XCTAssertTrue(panel.isStashed)
        XCTAssertEqual(focus.restoreReturnTargetCount, 1)
    }

    func testTypedNotionSchemeAndDatabasePeekURLActivateResolvedPage() {
        let panel = RuntimePanelCoordinator()
        let runtime = makeRuntime(panel: panel)

        runtime.pageURLText =
            "notion://www.notion.so/acme/\(firstPageID)?v=33333333333333333333333333333333&p=\(secondPageID)&pm=s"
        XCTAssertTrue(runtime.validatePageURL())

        XCTAssertEqual(runtime.activePage?.pageID, secondPageID)
        XCTAssertEqual(
            runtime.activePage?.canonicalURL.absoluteString,
            "https://www.notion.com/acme/\(secondPageID)"
        )
        XCTAssertEqual(runtime.lastActivationSource, .typedURL)
    }
}
