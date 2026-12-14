import AppKit
import QuartzCore

@MainActor
protocol PiPPanelWindow: AnyObject {
    var frame: CGRect { get }
    var isVisible: Bool { get }
    var isExpanded: Bool { get }
    var isTrackpadMoveActive: Bool { get }
    var isInLiveResize: Bool { get }
    var onClose: (@MainActor () -> Void)? { get set }
    func present()
    func presentFromStash(
        placement: PanelStashPlacement,
        restoredFrame: CGRect,
        completion: @escaping @MainActor () -> Void
    )
    func presentForPullReveal(at frame: CGRect)
    func pulseLocateHalo()
    func playSpaceTransition(
        _ animation: SpaceTransitionAnimation,
        completion: @escaping @MainActor () -> Void
    )
    func cancelSpaceTransition()
    func orderOut()
    func dismissForStash(
        toward placement: PanelStashPlacement,
        restoring restoreFrame: CGRect,
        completion: @escaping @MainActor () -> Void
    )
    /// Hides the panel where it is, without moving it toward a screen edge.
    /// Used when the stash handle is turned off, so there is no edge to go to.
    func dismissInPlace(
        restoring restoreFrame: CGRect,
        completion: @escaping @MainActor () -> Void
    )
    func cancelPendingStashDismissal()
    func restoreFromExpandedState()
    func setFrame(_ frame: CGRect, display: Bool)
    func setFrame(_ frame: CGRect, display: Bool, animate: Bool)
    func setFrame(
        _ frame: CGRect,
        display: Bool,
        animate: Bool,
        completion: @escaping @MainActor () -> Void
    )
}

extension PiPPanelWindow {
    var isTrackpadMoveActive: Bool { false }
    var isInLiveResize: Bool { false }

    func cancelPendingStashDismissal() {}

    func presentForPullReveal(at frame: CGRect) {
        setFrame(frame, display: false)
        present()
    }

    func pulseLocateHalo() {}

    func playSpaceTransition(
        _: SpaceTransitionAnimation,
        completion: @escaping @MainActor () -> Void
    ) {
        completion()
    }

    func cancelSpaceTransition() {}

    func presentFromStash(
        placement: PanelStashPlacement,
        restoredFrame: CGRect,
        completion: @escaping @MainActor () -> Void
    ) {
        setFrame(restoredFrame, display: false)
        present()
        completion()
    }

    func setFrame(_ frame: CGRect, display: Bool, animate: Bool) {
        setFrame(frame, display: display)
    }

    func setFrame(
        _ frame: CGRect,
        display: Bool,
        animate: Bool,
        completion: @escaping @MainActor () -> Void
    ) {
        setFrame(frame, display: display, animate: animate)
        completion()
    }
}

extension PiPPanelWindow {
    func dismissForStash(
        toward placement: PanelStashPlacement,
        restoring restoreFrame: CGRect,
        completion: @escaping @MainActor () -> Void
    ) {
        setFrame(restoreFrame, display: false)
        orderOut()
        completion()
    }

    func dismissInPlace(
        restoring restoreFrame: CGRect,
        completion: @escaping @MainActor () -> Void
    ) {
        setFrame(restoreFrame, display: false)
        orderOut()
        completion()
    }
}

@MainActor
protocol PiPStashHandle: AnyObject {
    var isVisible: Bool { get }
    func configurePullRevealTravel(_ travel: CGFloat)
    func present(
        placement: PanelStashPlacement,
        onRestore: @escaping @MainActor () -> Void,
        onPlacementChange: @escaping @MainActor (PanelStashPlacement) -> Void,
        onPullRevealChange: @escaping @MainActor (CGFloat) -> Void,
        onPullRevealEnd: @escaping @MainActor (CGFloat) -> Bool
    )
    func present(
        placement: PanelStashPlacement,
        entrance: PiPStashHandleEntrance,
        onRestore: @escaping @MainActor () -> Void,
        onPlacementChange: @escaping @MainActor (PanelStashPlacement) -> Void,
        onPullRevealChange: @escaping @MainActor (CGFloat) -> Void,
        onPullRevealEnd: @escaping @MainActor (CGFloat) -> Bool
    )
    func dismissForRestore()
    func playSpaceTransition(
        _ animation: SpaceTransitionAnimation,
        completion: @escaping @MainActor () -> Void
    )
    func cancelSpaceTransition()
    func orderOut()
    func setPrewarmHandler(_ handler: (@MainActor () -> Void)?)
}

enum PiPStashHandleEntrance: Equatable, Sendable {
    case immediate
    case coordinated
}

extension PiPStashHandle {
    func configurePullRevealTravel(_ travel: CGFloat) {}

    func present(
        placement: PanelStashPlacement,
        entrance: PiPStashHandleEntrance,
        onRestore: @escaping @MainActor () -> Void,
        onPlacementChange: @escaping @MainActor (PanelStashPlacement) -> Void,
        onPullRevealChange: @escaping @MainActor (CGFloat) -> Void,
        onPullRevealEnd: @escaping @MainActor (CGFloat) -> Bool
    ) {
        present(
            placement: placement,
            onRestore: onRestore,
            onPlacementChange: onPlacementChange,
            onPullRevealChange: onPullRevealChange,
            onPullRevealEnd: onPullRevealEnd
        )
    }

    func dismissForRestore() {
        orderOut()
    }

    func playSpaceTransition(
        _: SpaceTransitionAnimation,
        completion: @escaping @MainActor () -> Void
    ) {
        completion()
    }

    func cancelSpaceTransition() {}
    func setPrewarmHandler(_ handler: (@MainActor () -> Void)?) {}
}

enum PanelStashTransition {
    static let duration = MotionTokens.Duration.fast
    static let handleSettleDuration = MotionTokens.Duration.quick
    static let handleSettleDelay: Duration = .milliseconds(140)
    static let handleSettleOffset: CGFloat = 12

    private static let horizontalCompression: CGFloat = 0.88
    private static let verticalCompression: CGFloat = 0.94
    private static let outwardTravel: CGFloat = 48

    static func panelTargetFrame(
        from frame: CGRect,
        toward placement: PanelStashPlacement
    ) -> CGRect {
        let anchor = CGPoint(x: placement.frame.midX, y: placement.frame.midY)
        let outwardOffset = placement.side == .left ? -outwardTravel : outwardTravel
        return CGRect(
            x: anchor.x + (frame.minX - anchor.x) * horizontalCompression + outwardOffset,
            y: anchor.y + (frame.minY - anchor.y) * verticalCompression,
            width: frame.width * horizontalCompression,
            height: frame.height * verticalCompression
        )
    }

    static func unsettledHandleFrame(for placement: PanelStashPlacement) -> CGRect {
        placement.frame.offsetBy(
            dx: placement.side == .left ? -handleSettleOffset : handleSettleOffset,
            dy: 0
        )
    }

    static func timingFunction() -> CAMediaTimingFunction {
        CAMediaTimingFunction(controlPoints: 0.65, 0, 0.35, 1)
    }

    /// With no stash handle, the panel fades out where it is: short enough to
    /// feel like it simply disappears, long enough not to look like a glitch.
    static let inPlaceDismissDuration = MotionTokens.Duration.quick
    private static let inPlaceDismissScale: CGFloat = 0.97

    static func inPlaceDismissTargetFrame(from frame: CGRect) -> CGRect {
        let width = frame.width * inPlaceDismissScale
        let height = frame.height * inPlaceDismissScale
        return CGRect(
            x: frame.midX - width / 2,
            y: frame.midY - height / 2,
            width: width,
            height: height
        )
    }

    static func inPlaceDismissTimingFunction() -> CAMediaTimingFunction {
        CAMediaTimingFunction(name: .easeIn)
    }
}

enum PiPPresentationState: Equatable, Sendable {
    case unavailable
    case visible
    case stashed
}

@MainActor
protocol PiPPanelCoordinating: AnyObject {
    var onExternalPresentationAction: (@MainActor () -> Void)? { get set }
    var onPresentationStateChange: (@MainActor () -> Void)? { get set }
    var currentPage: NotionPageReference? { get }
    var currentCustomURL: CustomPinnedURL? { get }
    var presentationState: PiPPresentationState { get }
    var isExpanded: Bool { get }
    func show(page: NotionPageReference)
    func show(page: NotionPageReference, restoration: DurablePageRestoration?)
    func show(customURL: CustomPinnedURL)
    /// Pins a page at launch while leaving the panel stashed, without loading it.
    func restoreStashed(page: NotionPageReference, restoration: DurablePageRestoration?)
    /// Pins a custom URL at launch while leaving the panel stashed, without loading it.
    func restoreStashed(customURL: CustomPinnedURL)
    func reloadPinnedPage(_ page: NotionPageReference)
    func reloadCustomPinnedURL(_ url: CustomPinnedURL)
    func createNewPage()
    func showCurrentPage() -> Bool
    func showCurrentPageFromShortcut(
        measurement: ShortcutPresentationMeasurement
    ) -> Bool
    func stashCurrentPageImmediately() -> Bool
    func stashOrRestoreCurrentPage() -> Bool
    func performGlobalShortcutAction() -> Bool
    func replace(page: NotionPageReference)
    func replace(page: NotionPageReference, restoration: DurablePageRestoration?)
    func setStashHandleHidden(_ hidden: Bool)
}

extension PiPPanelCoordinating {
    var onExternalPresentationAction: (@MainActor () -> Void)? {
        get { nil }
        set {}
    }

    var onPresentationStateChange: (@MainActor () -> Void)? {
        get { nil }
        set {}
    }

    func show(page: NotionPageReference, restoration: DurablePageRestoration?) {
        show(page: page)
    }

    var currentCustomURL: CustomPinnedURL? { nil }
    var isExpanded: Bool { false }

    func show(customURL _: CustomPinnedURL) {}

    func restoreStashed(page: NotionPageReference, restoration: DurablePageRestoration?) {
        show(page: page, restoration: restoration)
    }

    func restoreStashed(customURL: CustomPinnedURL) {
        show(customURL: customURL)
    }

    func reloadCustomPinnedURL(_: CustomPinnedURL) {}

    func createNewPage() {}

    func replace(page: NotionPageReference, restoration: DurablePageRestoration?) {
        replace(page: page)
    }

    func performGlobalShortcutAction() -> Bool {
        stashOrRestoreCurrentPage()
    }

    func setStashHandleHidden(_: Bool) {}

    func showCurrentPageFromShortcut(
        measurement: ShortcutPresentationMeasurement
    ) -> Bool {
        let result = showCurrentPage()
        let outcome: PerformanceOutcome = result ? .success : .failure
        let metadata = PerformanceMetadata(webViewRetention: .unknown)
        measurement.signposter.end(
            measurement.requestToken,
            outcome: outcome,
            metadata: metadata
        )
        measurement.signposter.end(
            measurement.usefulContentToken,
            outcome: outcome,
            metadata: metadata
        )
        return result
    }

    func stashCurrentPageImmediately() -> Bool {
        stashOrRestoreCurrentPage()
    }
}
