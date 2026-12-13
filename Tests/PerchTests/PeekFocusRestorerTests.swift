import Foundation
import XCTest
@testable import Perch

@MainActor
final class PeekFocusRestorerTests: XCTestCase {
    func testPassivePeekRestoresThePreviouslyFrontmostApplication() {
        let previous = FocusApplicationSpy(processIdentifier: 101)
        let perch = FocusApplicationSpy(processIdentifier: 202)
        let frontmost = FrontmostApplicationProvider(previous.application)
        let monitor = PeekInteractionMonitorSpy()
        let restorer = PeekFocusRestorer(
            currentProcessIdentifier: perch.processIdentifier,
            frontmostApplication: { frontmost.application },
            interactionMonitor: monitor
        )

        restorer.beginPeek()
        frontmost.application = perch.application
        restorer.finishPeek()

        XCTAssertEqual(previous.activationCount, 1)
    }

    func testInteractionWithPiPSuppressesFocusRestoration() {
        let previous = FocusApplicationSpy(processIdentifier: 101)
        let perch = FocusApplicationSpy(processIdentifier: 202)
        let frontmost = FrontmostApplicationProvider(previous.application)
        let monitor = PeekInteractionMonitorSpy()
        let restorer = PeekFocusRestorer(
            currentProcessIdentifier: perch.processIdentifier,
            frontmostApplication: { frontmost.application },
            interactionMonitor: monitor
        )

        restorer.beginPeek()
        frontmost.application = perch.application
        monitor.simulateInteraction()
        restorer.finishPeek()

        XCTAssertEqual(previous.activationCount, 0)
    }

    func testAnotherApplicationTakingFocusSuppressesStaleRestoration() {
        let previous = FocusApplicationSpy(processIdentifier: 101)
        let perch = FocusApplicationSpy(processIdentifier: 202)
        let other = FocusApplicationSpy(processIdentifier: 303)
        let frontmost = FrontmostApplicationProvider(previous.application)
        let restorer = PeekFocusRestorer(
            currentProcessIdentifier: perch.processIdentifier,
            frontmostApplication: { frontmost.application },
            interactionMonitor: PeekInteractionMonitorSpy()
        )

        restorer.beginPeek()
        frontmost.application = other.application
        restorer.finishPeek()

        XCTAssertEqual(previous.activationCount, 0)
    }

    func testTerminatedPreviousApplicationIsNotActivated() {
        let previous = FocusApplicationSpy(processIdentifier: 101)
        let perch = FocusApplicationSpy(processIdentifier: 202)
        let frontmost = FrontmostApplicationProvider(previous.application)
        let restorer = PeekFocusRestorer(
            currentProcessIdentifier: perch.processIdentifier,
            frontmostApplication: { frontmost.application },
            interactionMonitor: PeekInteractionMonitorSpy()
        )

        restorer.beginPeek()
        previous.isTerminated = true
        frontmost.application = perch.application
        restorer.finishPeek()

        XCTAssertEqual(previous.activationCount, 0)
    }

    func testReturnTargetRestoresPreviouslyFrontmostApplicationEvenAfterInteraction() {
        let previous = FocusApplicationSpy(processIdentifier: 101)
        let perch = FocusApplicationSpy(processIdentifier: 202)
        let frontmost = FrontmostApplicationProvider(previous.application)
        let monitor = PeekInteractionMonitorSpy()
        let restorer = PeekFocusRestorer(
            currentProcessIdentifier: perch.processIdentifier,
            frontmostApplication: { frontmost.application },
            interactionMonitor: monitor
        )

        restorer.captureReturnTarget()
        frontmost.application = perch.application
        monitor.simulateInteraction()
        restorer.restoreReturnTarget()

        XCTAssertEqual(previous.activationCount, 1)
    }

    func testReturnTargetDoesNotStealFocusWhenAnotherApplicationIsFrontmost() {
        let previous = FocusApplicationSpy(processIdentifier: 101)
        let perch = FocusApplicationSpy(processIdentifier: 202)
        let other = FocusApplicationSpy(processIdentifier: 303)
        let frontmost = FrontmostApplicationProvider(previous.application)
        let restorer = PeekFocusRestorer(
            currentProcessIdentifier: perch.processIdentifier,
            frontmostApplication: { frontmost.application },
            interactionMonitor: PeekInteractionMonitorSpy()
        )

        restorer.captureReturnTarget()
        frontmost.application = other.application
        restorer.restoreReturnTarget()

        XCTAssertEqual(previous.activationCount, 0)
    }

    func testReturnTargetIsNotActivatedWhenTerminated() {
        let previous = FocusApplicationSpy(processIdentifier: 101)
        let perch = FocusApplicationSpy(processIdentifier: 202)
        let frontmost = FrontmostApplicationProvider(previous.application)
        let restorer = PeekFocusRestorer(
            currentProcessIdentifier: perch.processIdentifier,
            frontmostApplication: { frontmost.application },
            interactionMonitor: PeekInteractionMonitorSpy()
        )

        restorer.captureReturnTarget()
        previous.isTerminated = true
        frontmost.application = perch.application
        restorer.restoreReturnTarget()

        XCTAssertEqual(previous.activationCount, 0)
    }

    func testReturnTargetIsConsumedOnceAndCleared() {
        let previous = FocusApplicationSpy(processIdentifier: 101)
        let perch = FocusApplicationSpy(processIdentifier: 202)
        let frontmost = FrontmostApplicationProvider(previous.application)
        let restorer = PeekFocusRestorer(
            currentProcessIdentifier: perch.processIdentifier,
            frontmostApplication: { frontmost.application },
            interactionMonitor: PeekInteractionMonitorSpy()
        )

        restorer.captureReturnTarget()
        frontmost.application = perch.application
        restorer.restoreReturnTarget()
        restorer.restoreReturnTarget()

        XCTAssertEqual(previous.activationCount, 1)
    }

    func testCaptureReturnTargetIgnoresPerchWhenAlreadyFrontmost() {
        let perch = FocusApplicationSpy(processIdentifier: 202)
        let frontmost = FrontmostApplicationProvider(perch.application)
        let restorer = PeekFocusRestorer(
            currentProcessIdentifier: perch.processIdentifier,
            frontmostApplication: { frontmost.application },
            interactionMonitor: PeekInteractionMonitorSpy()
        )

        restorer.captureReturnTarget()
        restorer.restoreReturnTarget()

        XCTAssertEqual(perch.activationCount, 0)
    }

    func testCancelPeekPreservesCapturedReturnTargetForLatchedSessions() {
        let previous = FocusApplicationSpy(processIdentifier: 101)
        let perch = FocusApplicationSpy(processIdentifier: 202)
        let frontmost = FrontmostApplicationProvider(previous.application)
        let monitor = PeekInteractionMonitorSpy()
        let restorer = PeekFocusRestorer(
            currentProcessIdentifier: perch.processIdentifier,
            frontmostApplication: { frontmost.application },
            interactionMonitor: monitor
        )

        restorer.beginPeek()
        restorer.captureReturnTarget()
        frontmost.application = perch.application
        restorer.cancelPeek()
        restorer.restoreReturnTarget()

        XCTAssertEqual(previous.activationCount, 1)
    }

    func testClearReturnTargetDropsCapturedApplication() {
        let previous = FocusApplicationSpy(processIdentifier: 101)
        let perch = FocusApplicationSpy(processIdentifier: 202)
        let frontmost = FrontmostApplicationProvider(previous.application)
        let restorer = PeekFocusRestorer(
            currentProcessIdentifier: perch.processIdentifier,
            frontmostApplication: { frontmost.application },
            interactionMonitor: PeekInteractionMonitorSpy()
        )

        restorer.captureReturnTarget()
        frontmost.application = perch.application
        restorer.clearReturnTarget()
        restorer.restoreReturnTarget()

        XCTAssertEqual(previous.activationCount, 0)
    }
}

@MainActor
final class FrontmostApplicationProvider {
    var application: PeekFocusApplication?

    init(_ application: PeekFocusApplication?) {
        self.application = application
    }
}

@MainActor
final class FocusApplicationSpy {
    let processIdentifier: pid_t
    var isTerminated = false
    private(set) var activationCount = 0

    init(processIdentifier: pid_t) {
        self.processIdentifier = processIdentifier
    }

    var application: PeekFocusApplication {
        PeekFocusApplication(
            processIdentifier: processIdentifier,
            isTerminated: { [weak self] in self?.isTerminated ?? true },
            activate: { [weak self] in
                self?.activationCount += 1
                return self != nil
            }
        )
    }
}

@MainActor
final class PeekInteractionMonitorSpy: PeekInteractionMonitoring {
    private var onInteraction: (@MainActor () -> Void)?

    func start(onInteraction: @escaping @MainActor () -> Void) {
        self.onInteraction = onInteraction
    }

    func stop() {
        onInteraction = nil
    }

    func simulateInteraction() {
        onInteraction?()
    }
}
