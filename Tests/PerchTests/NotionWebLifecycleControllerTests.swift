import Combine
@testable import Perch
import XCTest

@MainActor
final class NotionWebLifecycleControllerTests: XCTestCase {
    func testHiddenHostedViewSuspendsAndRemainsWarmUntilEvictionIsRequested() {
        var evictionCount = 0
        let controller = NotionWebLifecycleController(initialState: .active)
        controller.onEvictionRequested = { evictionCount += 1 }

        controller.panelDidHide()
        XCTAssertTrue(controller.suspend(hasWebView: true))

        XCTAssertEqual(controller.visibility, .hidden)
        XCTAssertEqual(controller.state, .suspended)
        XCTAssertTrue(controller.shouldHostWebView(hasWebView: true))
        XCTAssertEqual(evictionCount, 0)

        XCTAssertTrue(controller.requestEvictionIfEligible())

        XCTAssertEqual(evictionCount, 1)
    }

    func testShowingDuringWarmRetentionResumesPreviousNavigationState() {
        var evictionCount = 0
        let controller = NotionWebLifecycleController(initialState: .loading)
        controller.onEvictionRequested = { evictionCount += 1 }
        controller.panelDidHide()
        controller.suspend(hasWebView: true)
        controller.publishNavigationState(.active)

        let command = controller.panelDidShow(hasWebView: true, hasActivePage: true)

        XCTAssertEqual(command, .restorePreviousState(.active))
        XCTAssertEqual(controller.state, .active)
        XCTAssertTrue(controller.shouldHostWebView(hasWebView: true))
        XCTAssertEqual(evictionCount, 0)
    }

    func testMemoryPressureEvictionRespectsVisibilityAndProtection() {
        var evictionCount = 0
        let controller = NotionWebLifecycleController(initialState: .active)
        controller.onEvictionRequested = { evictionCount += 1 }
        controller.panelDidHide()
        controller.suspend(hasWebView: true)
        controller.setEvictionProtected(true)

        XCTAssertFalse(controller.requestEvictionIfEligible())
        XCTAssertTrue(controller.requestEvictionIfEligible(ignoringProtection: true))
        XCTAssertEqual(evictionCount, 1)

        evictionCount = 0
        controller.setEvictionProtected(false)
        XCTAssertTrue(controller.requestEvictionIfEligible())
        XCTAssertEqual(evictionCount, 1)
    }

    func testMemoryFootprintHighWaterEvictsWhenExceedingThreshold() {
        var evictionCount = 0
        var memoryActions: [@MainActor () -> Void] = []
        let state = FootprintBox(bytes: 400 * 1024 * 1024)
        let controller = NotionWebLifecycleController(
            initialState: .active,
            memoryCheckInterval: 900,
            memoryHighWaterBytes: 900 * 1024 * 1024,
            scheduleMemoryCheck: { _, action in
                memoryActions.append(action)
                return AnyCancellable {}
            },
            readMemoryFootprintBytes: { state.bytes }
        )
        controller.onEvictionRequested = { evictionCount += 1 }
        controller.panelDidHide()
        controller.suspend(hasWebView: true)

        XCTAssertEqual(memoryActions.count, 1)
        memoryActions.last?()
        XCTAssertEqual(evictionCount, 0)
        XCTAssertEqual(memoryActions.count, 2)

        state.bytes = 950 * 1024 * 1024
        memoryActions.last?()
        XCTAssertEqual(evictionCount, 1)
    }

    func testMemoryFootprintThresholdDrainsInactivePoolBeforeEvictingActiveView() {
        var evictionCount = 0
        var poolTrimCount = 0
        var memoryActions: [@MainActor () -> Void] = []
        let state = FootprintBox(bytes: 950 * 1024 * 1024)
        let controller = NotionWebLifecycleController(
            initialState: .active,
            memoryCheckInterval: 900,
            memoryHighWaterBytes: 900 * 1024 * 1024,
            scheduleMemoryCheck: { _, action in
                memoryActions.append(action)
                return AnyCancellable {}
            },
            readMemoryFootprintBytes: { state.bytes }
        )
        controller.onEvictionRequested = { evictionCount += 1 }
        controller.onMemoryThresholdExceeded = {
            if poolTrimCount == 0 {
                poolTrimCount += 1
                return true
            }
            return false
        }
        controller.panelDidHide()
        controller.suspend(hasWebView: true)

        memoryActions.last?()
        XCTAssertEqual(poolTrimCount, 1)
        XCTAssertEqual(evictionCount, 0)
        XCTAssertEqual(memoryActions.count, 2)

        memoryActions.last?()
        XCTAssertEqual(evictionCount, 1)
    }

    func testShowingWithoutRetainedViewRequestsActivePageLoad() {
        let controller = NotionWebLifecycleController(initialState: .suspended)
        controller.panelDidHide()

        XCTAssertEqual(
            controller.panelDidShow(hasWebView: false, hasActivePage: true),
            .loadActivePage
        )
    }

    func testOfflineModePausesIdleAndMemoryThresholdEvictionUntilBackOnline() {
        var evictionCount = 0
        var idleActions: [@MainActor () -> Void] = []
        var memoryActions: [@MainActor () -> Void] = []
        let footprint = FootprintBox(bytes: 950 * 1024 * 1024)
        let controller = NotionWebLifecycleController(
            initialState: .active,
            idleDelay: 60,
            scheduleEviction: { _, action in
                idleActions.append(action)
                return AnyCancellable {}
            },
            memoryCheckInterval: 30,
            memoryHighWaterBytes: 900 * 1024 * 1024,
            scheduleMemoryCheck: { _, action in
                memoryActions.append(action)
                return AnyCancellable {}
            },
            readMemoryFootprintBytes: { footprint.bytes }
        )
        controller.onEvictionRequested = { evictionCount += 1 }
        controller.setOffline(true)
        controller.panelDidHide()
        controller.suspend(hasWebView: true)

        // Idle timer and RSS check reschedule without evicting while offline.
        idleActions.last?()
        memoryActions.last?()
        XCTAssertEqual(evictionCount, 0)
        XCTAssertFalse(controller.requestEvictionIfEligible())

        // Critical OS memory pressure can still force eviction.
        XCTAssertTrue(controller.requestEvictionIfEligible(ignoringProtection: true))
        XCTAssertEqual(evictionCount, 1)

        // Re-suspend and transition back online -> normal eviction resumes.
        controller.setState(.active)
        controller.suspend(hasWebView: true)
        controller.setOffline(false)
        XCTAssertTrue(controller.requestEvictionIfEligible())
        XCTAssertEqual(evictionCount, 2)
    }
}

@MainActor
private final class FootprintBox {
    var bytes: UInt64?

    init(bytes: UInt64?) {
        self.bytes = bytes
    }
}
