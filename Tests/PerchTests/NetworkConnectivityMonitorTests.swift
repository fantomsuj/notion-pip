import Combine
import Foundation
import os
@testable import Perch
import XCTest

@MainActor
final class NetworkConnectivityMonitorTests: XCTestCase {
    func testFirstObservationPublishesImmediatelyWithoutWaitingForDebounce() {
        var scheduledDelays: [TimeInterval] = []
        let monitor = NetworkConnectivityMonitor(
            offlineDebounceDelay: 0.25,
            reconnectSettleDelay: 1.5,
            scheduleDelay: { delay, _ in
                scheduledDelays.append(delay)
                return AnyCancellable {}
            }
        )

        XCTAssertEqual(monitor.status, .unknown)

        monitor.handleRawStatus(.offline)

        XCTAssertEqual(monitor.status, .offline)
        XCTAssertTrue(scheduledDelays.isEmpty)
    }

    func testOfflineDropDebouncesAndCancelsWhenOnlineReturnsBeforeDeadline() {
        var scheduled: [(delay: TimeInterval, action: @MainActor () -> Void, cancelled: Bool)] = []
        let monitor = NetworkConnectivityMonitor(
            offlineDebounceDelay: 0.25,
            reconnectSettleDelay: 1.5,
            scheduleDelay: { delay, action in
                let index = scheduled.count
                scheduled.append((delay, action, false))
                return AnyCancellable {
                    scheduled[index].cancelled = true
                }
            }
        )

        monitor.handleRawStatus(.online)
        XCTAssertEqual(monitor.status, .online)

        // Flap offline, then recover before debounce fires.
        monitor.handleRawStatus(.offline)
        XCTAssertEqual(monitor.status, .online)
        XCTAssertEqual(scheduled.count, 1)
        XCTAssertEqual(scheduled[0].delay, 0.25)

        monitor.handleRawStatus(.online)
        XCTAssertTrue(scheduled[0].cancelled)
        scheduled[0].action()
        XCTAssertEqual(monitor.status, .online)

        // Sustained offline drop commits once debounce elapses.
        monitor.handleRawStatus(.offline)
        XCTAssertEqual(scheduled.count, 2)
        scheduled[1].action()
        XCTAssertEqual(monitor.status, .offline)
    }

    func testReconnectWaitsForSettleDelayAndIgnoresDuplicateRawUpdates() {
        var scheduled: [(delay: TimeInterval, action: @MainActor () -> Void, cancelled: Bool)] = []
        var published: [NetworkConnectivityStatus] = []
        let monitor = NetworkConnectivityMonitor(
            offlineDebounceDelay: 0.25,
            reconnectSettleDelay: 1.5,
            scheduleDelay: { delay, action in
                let index = scheduled.count
                scheduled.append((delay, action, false))
                return AnyCancellable {
                    scheduled[index].cancelled = true
                }
            }
        )
        let cancellable = monitor.statusPublisher.sink { published.append($0) }
        defer { cancellable.cancel() }

        monitor.handleRawStatus(.offline)
        XCTAssertEqual(monitor.status, .offline)

        // Repeated .online reports should not restart or duplicate the settle timer.
        monitor.handleRawStatus(.online)
        monitor.handleRawStatus(.online)
        XCTAssertEqual(scheduled.count, 1)
        XCTAssertEqual(scheduled[0].delay, 1.5)
        XCTAssertEqual(monitor.status, .offline)

        // Dropping back offline cancels the pending reconnect.
        monitor.handleRawStatus(.offline)
        XCTAssertTrue(scheduled[0].cancelled)
        scheduled[0].action()
        XCTAssertEqual(monitor.status, .offline)

        // Stable reconnect publishes once settle timer finishes.
        monitor.handleRawStatus(.online)
        XCTAssertEqual(scheduled.count, 2)
        scheduled[1].action()
        XCTAssertEqual(monitor.status, .online)
        XCTAssertEqual(published, [.unknown, .offline, .online])
    }

    func testStartAndStopManageUnderlyingMonitorIdempotently() {
        var startCount = 0
        let stopCount = OSAllocatedUnfairLock(initialState: 0)
        var emit: (@Sendable (NetworkConnectivityStatus) -> Void)?
        let monitor = NetworkConnectivityMonitor(
            offlineDebounceDelay: 0,
            reconnectSettleDelay: 0,
            startRawMonitor: { handler in
                startCount += 1
                emit = handler
                return {
                    stopCount.withLock { $0 += 1 }
                }
            }
        )

        monitor.start()
        monitor.start()
        XCTAssertEqual(startCount, 1)
        XCTAssertNotNil(emit)

        monitor.stop()
        monitor.stop()
        XCTAssertEqual(stopCount.withLock { $0 }, 1)
    }
}
