import AppKit
import SwiftUI
import XCTest
@testable import Perch

@MainActor
final class PiPPanelGeometryTests: XCTestCase {
    func testMoveBurstReadsLatestFrameOnceAndCancellationDropsPendingWork() async {
        let scheduler = PanelMoveScheduler()
        let panel = EdgeHandleDropFramePanel(frame: .zero)
        var reads: [Int] = []
        for value in 1...100 {
            panel.setFrame(CGRect(x: CGFloat(value), y: 0, width: 400, height: 300), display: false)
            scheduler.enqueue { reads.append(Int(panel.frame.origin.x)) }
        }
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertEqual(reads, [100])
        scheduler.enqueue { reads.append(-1) }
        scheduler.cancel()
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertEqual(reads, [100])
    }

    func testDropCompositionForwardsTitleProviderToProductionHandle() async throws {
        let visibleFrame = CGRect(x: 0, y: 0, width: 1_200, height: 900)
        let handlePanel = makeDropHandlePanel()
        let titleProvider = GeometryDropTitleProvider(title: "Stored Roadmap")
        let dropComposition = NotionPageDropComposition(
            dropTitleProvider: titleProvider,
            makeStashHandle: { dropTitleProvider, onDropNotionPage in
                PiPStashHandleController(
                    visibleFramesProvider: { [visibleFrame] },
                    dropTitleProvider: dropTitleProvider,
                    onDropNotionPage: onDropNotionPage,
                    handlePanel: handlePanel,
                    shelfPanel: self.makeDropHandlePanel(),
                    shelfDismissDelay: .zero
                )
            }
        )
        dropComposition.stashHandle.present(
            placement: PanelStashPlacement(
                side: .right,
                frame: CGRect(x: 1_164, y: 402, width: 36, height: 96)
            ),
            onRestore: {},
            onPlacementChange: { _ in }
        )
        let handleView = try dropHandleView(in: handlePanel)
        let drop = try NotionPageDrop(
            validating: XCTUnwrap(
                URL(string: "https://www.notion.so/Roadmap-0123456789abcdef0123456789abcdef")
            ),
            sourceLabel: "Dragged Roadmap"
        )

        handleView.onDropCandidateChanged(drop)
        for _ in 0..<20 where handleView.dropTargetModel.label != "Stored Roadmap" {
            await Task.yield()
        }

        XCTAssertEqual(handleView.dropTargetModel.label, "Stored Roadmap")
    }

    func testEdgeHandleDropPreviewIsInertAndCompletionRestoresCommittedFrame() async throws {
        let visibleFrame = CGRect(x: 0, y: 0, width: 1_200, height: 900)
        let committedFrame = CGRect(x: 240, y: 140, width: 560, height: 640)
        let panel = EdgeHandleDropFramePanel(frame: committedFrame)
        let handlePanel = makeDropHandlePanel()
        let shelfPanel = makeDropHandlePanel()
        let dropComposition = NotionPageDropComposition(
            makeStashHandle: { _, onDropNotionPage in
                PiPStashHandleController(
                    visibleFramesProvider: { [visibleFrame] },
                    onDropNotionPage: onDropNotionPage,
                    handlePanel: handlePanel,
                    shelfPanel: shelfPanel,
                    shelfDismissDelay: .zero
                )
            }
        )
        let pageLoader = EdgeHandleDropPageLoader()
        let coordinator = PiPPanelCoordinator(
            panel: panel,
            pageLoader: pageLoader,
            stashHandle: dropComposition.stashHandle,
            visibleFramesProvider: { [visibleFrame] }
        )
        let repository = RuntimePinnedPageRepository()
        let runtime = AppRuntime(
            panelCoordinator: coordinator,
            pageRepository: repository
        )
        dropComposition.bind(to: runtime)
        let currentPage = try NotionPageReference(
            validating: XCTUnwrap(
                URL(string: "https://www.notion.so/Roadmap-0123456789abcdef0123456789abcdef")
            )
        )
        let drop = try NotionPageDrop(
            validating: XCTUnwrap(
                URL(string: "https://www.notion.so/Design-System-fedcba9876543210fedcba9876543210")
            ),
            sourceLabel: "Design System"
        )
        runtime.activate(page: currentPage, source: .typedURL)
        try await repository.waitUntilSaveCount(1)
        XCTAssertTrue(coordinator.stash(visibleFrames: [visibleFrame]))
        let handleView = try dropHandleView(in: handlePanel)

        handleView.onDropCandidateChanged(drop)

        XCTAssertEqual(runtime.activePage, currentPage)
        XCTAssertEqual(runtime.lastActivationSource, .typedURL)
        let previewSavedPages = await repository.savedPages()
        XCTAssertEqual(previewSavedPages, [currentPage])
        XCTAssertEqual(pageLoader.activatedPages, [currentPage])
        XCTAssertFalse(panel.isVisible)
        XCTAssertEqual(panel.frame, committedFrame)

        handleView.onDropPerformed(drop)
        handleView.onDropPerformed(drop)
        try await repository.waitUntilSaveCount(2)

        XCTAssertEqual(runtime.activePage, drop.page)
        XCTAssertEqual(runtime.lastActivationSource, .edgeHandleDrop)
        let completedSavedPages = await repository.savedPages()
        XCTAssertEqual(completedSavedPages, [currentPage, drop.page])
        XCTAssertEqual(pageLoader.activatedPages, [currentPage, drop.page])
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(panel.frame, committedFrame)
    }

    func testTopEdgeTrackpadMoveTranslatesRealPanelInBothAxes() {
        let panel = KeyCapablePiPPanel(
            contentRect: CGRect(x: 100, y: 100, width: 400, height: 500),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        panel.setFrame(
            CGRect(x: 100, y: 100, width: 400, height: 500),
            display: false
        )
        defer { panel.orderOut(nil) }

        let consumed = panel.handleTopEdgeTrackpadMove(
            TopEdgeTrackpadMoveInput(
                phase: .began,
                momentumPhase: .none,
                hasPreciseScrollingDeltas: true,
                locationInContent: CGPoint(x: 200, y: 492),
                contentBounds: CGRect(x: 0, y: 0, width: 400, height: 500),
                isContentFlipped: false,
                isExpanded: false,
                visibleFrame: CGRect(x: 0, y: 0, width: 1_000, height: 800),
                translation: CGSize(width: 12, height: -9)
            )
        )

        XCTAssertTrue(consumed)
        XCTAssertEqual(panel.frame.origin, CGPoint(x: 112, y: 91))
    }

    func testTopEdgeTrackpadMoveAllowsHorizontalOverhangAndClampsVertically() {
        let panel = KeyCapablePiPPanel(
            contentRect: CGRect(x: 500, y: 200, width: 400, height: 500),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        panel.setFrame(
            CGRect(x: 500, y: 200, width: 400, height: 500),
            display: false
        )
        defer { panel.orderOut(nil) }

        let visibleFrame = CGRect(x: 0, y: 0, width: 1_000, height: 800)
        let consumed = panel.handleTopEdgeTrackpadMove(
            TopEdgeTrackpadMoveInput(
                phase: .began,
                momentumPhase: .none,
                hasPreciseScrollingDeltas: true,
                locationInContent: CGPoint(x: 200, y: 492),
                contentBounds: CGRect(x: 0, y: 0, width: 400, height: 500),
                isContentFlipped: false,
                isExpanded: false,
                visibleFrame: visibleFrame,
                translation: CGSize(width: 500, height: 500)
            )
        )
        let expected = PanelFramePolicy.clampedAllowingHorizontalOverhang(
            CGRect(x: 1_000, y: 700, width: 400, height: 500),
            visibleFrames: [visibleFrame],
            displayFrame: panel.screen?.frame
        )

        XCTAssertTrue(consumed)
        XCTAssertEqual(panel.frame.origin, expected.origin)
        XCTAssertEqual(panel.frame.origin.y, 300)
        XCTAssertGreaterThan(panel.frame.origin.x, visibleFrame.maxX - 400)
    }

    func testTopEdgeTrackpadMoveCanTravelPastLeftEdge() {
        let panel = KeyCapablePiPPanel(
            contentRect: CGRect(x: 40, y: 200, width: 400, height: 500),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        panel.setFrame(
            CGRect(x: 40, y: 200, width: 400, height: 500),
            display: false
        )
        defer { panel.orderOut(nil) }

        let consumed = panel.handleTopEdgeTrackpadMove(
            TopEdgeTrackpadMoveInput(
                phase: .began,
                momentumPhase: .none,
                hasPreciseScrollingDeltas: true,
                locationInContent: CGPoint(x: 200, y: 492),
                contentBounds: CGRect(x: 0, y: 0, width: 400, height: 500),
                isContentFlipped: false,
                isExpanded: false,
                visibleFrame: CGRect(x: 0, y: 0, width: 1_000, height: 800),
                translation: CGSize(width: -200, height: 0)
            )
        )

        XCTAssertTrue(consumed)
        XCTAssertEqual(panel.frame.origin, CGPoint(x: -160, y: 200))
    }

    func testPiPPanelConstrainFrameRectAllowsHorizontalOverhang() {
        let panel = KeyCapablePiPPanel(
            contentRect: CGRect(x: 100, y: 100, width: 400, height: 500),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        defer { panel.orderOut(nil) }
        let proposed = CGRect(x: -180, y: 120, width: 400, height: 500)

        let constrained = panel.constrainFrameRect(proposed, to: panel.screen)

        XCTAssertEqual(constrained.origin.x, -180)
        XCTAssertEqual(constrained.size, proposed.size)
    }

    func testRealPanelReportsTrackpadActivityUntilGestureEnds() {
        let panel = KeyCapablePiPPanel(
            contentRect: CGRect(x: 100, y: 100, width: 400, height: 500),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        defer { panel.orderOut(nil) }

        XCTAssertFalse(panel.isTrackpadMoveActive)

        _ = panel.handleTopEdgeTrackpadMove(
            TopEdgeTrackpadMoveInput(
                phase: .began,
                momentumPhase: .none,
                hasPreciseScrollingDeltas: true,
                locationInContent: CGPoint(x: 200, y: 492),
                contentBounds: CGRect(x: 0, y: 0, width: 400, height: 500),
                isContentFlipped: false,
                isExpanded: false,
                visibleFrame: CGRect(x: 0, y: 0, width: 1_000, height: 800),
                translation: CGSize(width: 12, height: -9)
            )
        )

        XCTAssertTrue(panel.isTrackpadMoveActive)

        _ = panel.handleTopEdgeTrackpadMove(
            TopEdgeTrackpadMoveInput(
                phase: .ended,
                momentumPhase: .none,
                hasPreciseScrollingDeltas: true,
                locationInContent: CGPoint(x: 200, y: 492),
                contentBounds: CGRect(x: 0, y: 0, width: 400, height: 500),
                isContentFlipped: false,
                isExpanded: false,
                visibleFrame: nil,
                translation: .zero
            )
        )

        XCTAssertFalse(panel.isTrackpadMoveActive)
    }

    func testOrderingOutPanelClearsInterruptedTrackpadMove() {
        let panel = KeyCapablePiPPanel(
            contentRect: CGRect(x: 100, y: 100, width: 400, height: 500),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        _ = panel.handleTopEdgeTrackpadMove(
            TopEdgeTrackpadMoveInput(
                phase: .began,
                momentumPhase: .none,
                hasPreciseScrollingDeltas: true,
                locationInContent: CGPoint(x: 200, y: 492),
                contentBounds: CGRect(x: 0, y: 0, width: 400, height: 500),
                isContentFlipped: false,
                isExpanded: false,
                visibleFrame: CGRect(x: 0, y: 0, width: 1_000, height: 800),
                translation: CGSize(width: 12, height: -9)
            )
        )
        XCTAssertTrue(panel.isTrackpadMoveActive)

        panel.orderOut()

        XCTAssertFalse(panel.isTrackpadMoveActive)
    }

    func testCornerLandingCurveNeverOvershoots() {
        let timing = KeyCapablePiPPanel.springTimingFunction()
        var controlPoints = [Float](repeating: 0, count: 2)

        for index in 0..<4 {
            controlPoints.withUnsafeMutableBufferPointer { buffer in
                timing.getControlPoint(at: index, values: buffer.baseAddress!)
            }
            XCTAssertTrue((0...1).contains(controlPoints[0]))
            XCTAssertTrue((0...1).contains(controlPoints[1]))
        }
        controlPoints.withUnsafeMutableBufferPointer { buffer in
            timing.getControlPoint(at: 1, values: buffer.baseAddress!)
        }
        // An ease-out: the curve rises faster than linear at the start.
        XCTAssertGreaterThan(controlPoints[1], controlPoints[0])
    }

    func testCancellingAnimatedFrameChangeStillRunsCompletion() {
        let panel = KeyCapablePiPPanel(
            contentRect: CGRect(x: 100, y: 100, width: 400, height: 500),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        defer { panel.orderOut(nil) }
        var completionCount = 0

        panel.setFrame(
            CGRect(x: 300, y: 200, width: 400, height: 500),
            display: false,
            animate: true
        ) {
            completionCount += 1
        }
        panel.cancelPendingStashDismissal()

        XCTAssertEqual(completionCount, 1)
        XCTAssertFalse(panel.isAnimatingFrame)

        panel.cancelFrameAnimation()

        XCTAssertEqual(completionCount, 1)
    }

    func testStartingNewFrameAnimationFinishesThePreviousOne() {
        let panel = KeyCapablePiPPanel(
            contentRect: CGRect(x: 100, y: 100, width: 400, height: 500),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        defer { panel.orderOut(nil) }
        var firstCompletionCount = 0

        panel.setFrame(
            CGRect(x: 300, y: 200, width: 400, height: 500),
            display: false,
            animate: true
        ) {
            firstCompletionCount += 1
        }
        panel.setFrame(
            CGRect(x: 40, y: 60, width: 400, height: 500),
            display: false
        )
        panel.setFrame(
            CGRect(x: 40, y: 60, width: 400, height: 500),
            display: false,
            animate: true
        ) {}

        XCTAssertEqual(firstCompletionCount, 1)
    }

    func testStashDismissalHoldsContentSizeWhileThePanelFrameShrinks() throws {
        try XCTSkipIf(
            NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
            "Reduce Motion skips the stash animation"
        )
        let panel = makeContainerPanel()
        defer { panel.orderOut(nil) }
        let container = try XCTUnwrap(panel.contentView as? PanelContentContainerView)
        let originalFrame = panel.frame
        let originalContentSize = container.content.frame.size
        var completionCount = 0

        panel.dismissForStash(
            toward: PanelStashPlacement(
                side: .right,
                frame: CGRect(x: 964, y: 392, width: 36, height: 96)
            ),
            restoring: originalFrame
        ) {
            completionCount += 1
        }
        // Stand in for one frame of the animation.
        panel.setFrame(originalFrame.insetBy(dx: 30, dy: 20), display: false)

        XCTAssertTrue(panel.isContentFrozen)
        XCTAssertEqual(container.content.frame.size, originalContentSize)
        XCTAssertLessThan(container.bounds.width, originalContentSize.width)

        panel.cancelPendingStashDismissal()

        XCTAssertFalse(panel.isContentFrozen)
        XCTAssertEqual(panel.frame, originalFrame)
        XCTAssertEqual(container.content.frame, container.bounds)
        XCTAssertEqual(container.content.frame.size, originalContentSize)
        XCTAssertEqual(completionCount, 0)
    }

    private func makeContainerPanel() -> KeyCapablePiPPanel {
        let panel = KeyCapablePiPPanel(
            contentRect: CGRect(x: 100, y: 100, width: 400, height: 500),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        panel.contentView = PanelContentContainerView(
            content: NSView(frame: CGRect(x: 0, y: 0, width: 400, height: 500))
        )
        return panel
    }

    func testStashAnimationCompressesTowardChosenHandle() {
        let frame = CGRect(x: 120, y: 80, width: 480, height: 720)
        let leftPlacement = PanelStashPlacement(
            side: .left,
            frame: CGRect(x: 0, y: 392, width: 36, height: 96)
        )
        let rightPlacement = PanelStashPlacement(
            side: .right,
            frame: CGRect(x: 964, y: 392, width: 36, height: 96)
        )

        let leftTarget = KeyCapablePiPPanel.stashAnimationTargetFrame(
            from: frame,
            toward: leftPlacement
        )
        let rightTarget = KeyCapablePiPPanel.stashAnimationTargetFrame(
            from: frame,
            toward: rightPlacement
        )

        XCTAssertLessThan(leftTarget.maxX, frame.maxX)
        XCTAssertGreaterThan(rightTarget.minX, frame.minX)
        XCTAssertEqual(leftTarget.width, frame.width * 0.88, accuracy: 0.001)
        XCTAssertEqual(rightTarget.width, frame.width * 0.88, accuracy: 0.001)
        XCTAssertEqual(leftTarget.height, frame.height * 0.94, accuracy: 0.001)
        XCTAssertEqual(rightTarget.height, frame.height * 0.94, accuracy: 0.001)
        XCTAssertEqual(leftTarget.midY, frame.midY, accuracy: 0.001)
        XCTAssertEqual(rightTarget.midY, frame.midY, accuracy: 0.001)
    }

    func testHandleSettleEndpointsMirrorAcrossScreenEdges() {
        let leftPlacement = PanelStashPlacement(
            side: .left,
            frame: CGRect(x: 0, y: 220, width: 36, height: 96)
        )
        let rightPlacement = PanelStashPlacement(
            side: .right,
            frame: CGRect(x: 964, y: 220, width: 36, height: 96)
        )

        let leftStart = PanelStashTransition.unsettledHandleFrame(for: leftPlacement)
        let rightStart = PanelStashTransition.unsettledHandleFrame(for: rightPlacement)

        XCTAssertEqual(leftStart.minX, leftPlacement.frame.minX - 12)
        XCTAssertEqual(rightStart.minX, rightPlacement.frame.minX + 12)
        XCTAssertEqual(leftStart.size, leftPlacement.frame.size)
        XCTAssertEqual(rightStart.size, rightPlacement.frame.size)
    }

    func testManualResizeCompletesSynchronouslyAfterProgrammaticFrameUpdate() {
        let visibleFrame = CGRect(x: 0, y: 0, width: 1_200, height: 900)
        let initialFrame = CGRect(x: 200, y: 200, width: 480, height: 600)
        let resizedFrame = CGRect(x: 200, y: 200, width: 620, height: 680)
        let panel = EdgeHandleDropFramePanel(frame: initialFrame)
        let coordinator = PiPPanelCoordinator(
            panel: panel,
            pageLoader: EdgeHandleDropPageLoader(),
            visibleFramesProvider: { [visibleFrame] }
        )
        var recordedSizes: [CGSize] = []
        coordinator.onManualResizeCompletion = { recordedSizes.append($0) }

        coordinator.reclampPanelFrame(visibleFrames: [visibleFrame])
        panel.setFrame(resizedFrame, display: false)
        NotificationCenter.default.post(
            name: NSWindow.didEndLiveResizeNotification,
            object: panel
        )

        XCTAssertEqual(recordedSizes, [resizedFrame.size])
    }

    func testWillStartLiveResizeClearsProgrammaticFrameFlagSoManualResizeIsRecorded() {
        let visibleFrame = CGRect(x: 0, y: 0, width: 1_200, height: 900)
        let initialFrame = CGRect(x: 100, y: 100, width: 480, height: 600)
        let resizedFrame = CGRect(x: 100, y: 100, width: 640, height: 700)
        let panel = EdgeHandleDropFramePanel(frame: initialFrame, defersAnimatedFrame: true)
        let coordinator = PiPPanelCoordinator(
            panel: panel,
            pageLoader: EdgeHandleDropPageLoader(),
            visibleFramesProvider: { [visibleFrame] }
        )
        var recordedSizes: [CGSize] = []
        coordinator.onManualResizeCompletion = { recordedSizes.append($0) }

        coordinator.snapPanelToCorner()
        NotificationCenter.default.post(
            name: NSWindow.willStartLiveResizeNotification,
            object: panel
        )
        panel.setFrame(resizedFrame, display: false)
        NotificationCenter.default.post(
            name: NSWindow.didEndLiveResizeNotification,
            object: panel
        )

        XCTAssertEqual(recordedSizes, [resizedFrame.size])
    }

    func testSpaceTransitionWindowAnimatorDrivesLayerOpacityWithoutMutatingWindowAlpha() {
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 200, height: 200),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = NSView(frame: CGRect(x: 0, y: 0, width: 200, height: 200))
        window.alphaValue = 1

        SpaceTransitionWindowAnimator.apply(
            SpaceTransitionMotionPolicy.departureFrame(direction: .toTrailing),
            to: [window]
        )

        XCTAssertEqual(window.alphaValue, 1)
        XCTAssertEqual((window.contentView?.superview ?? window.contentView)?.layer?.opacity, 0)

        SpaceTransitionWindowAnimator.restore([window])

        XCTAssertEqual(window.alphaValue, 1)
        XCTAssertEqual((window.contentView?.superview ?? window.contentView)?.layer?.opacity, 1)
    }

    private func makeDropHandlePanel() -> NSPanel {
        NSPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
    }

    private func dropHandleView(in panel: NSPanel) throws -> PiPStashHandleView {
        try XCTUnwrap(
            (panel.contentView as? NSHostingView<PiPStashHandleView>)?.rootView
        )
    }

}

@MainActor
private final class EdgeHandleDropFramePanel: PiPPanelWindow {
    private(set) var frame: CGRect
    private(set) var isVisible = false
    let isExpanded = false
    let defersAnimatedFrame: Bool
    var onClose: (@MainActor () -> Void)?

    init(frame: CGRect, defersAnimatedFrame: Bool = false) {
        self.frame = frame
        self.defersAnimatedFrame = defersAnimatedFrame
    }

    func present() {
        isVisible = true
    }

    func pulseLocateHalo() {}

    func orderOut() {
        isVisible = false
    }

    func restoreFromExpandedState() {}

    func setFrame(_ frame: CGRect, display: Bool) {
        self.frame = frame
    }

    func setFrame(
        _ frame: CGRect,
        display: Bool,
        animate: Bool,
        completion: @escaping @MainActor () -> Void
    ) {
        self.frame = frame
        if !(animate && defersAnimatedFrame) {
            completion()
        }
    }
}

@MainActor
private final class EdgeHandleDropPageLoader: NotionPageLoading {
    private(set) var activatedPages: [NotionPageReference] = []

    func activate(page: NotionPageReference) {
        activatedPages.append(page)
    }

    func reloadPinnedPage(_ page: NotionPageReference) {}
}

private actor GeometryDropTitleProvider: NotionPageDropTitleProviding {
    let title: String

    init(title: String) {
        self.title = title
    }

    func displayTitle(for pageID: String) async -> String? {
        title
    }
}
