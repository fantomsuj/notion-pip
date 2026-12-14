import AppKit
import QuartzCore
import SwiftUI
import WebKit

final class KeyCapablePiPPanel: NSPanel, PiPPanelWindow {
    static let stashCloseButtonLabel = "Stash Perch to Side"
    static let stashCloseButtonHelp = "Move Perch to the nearest screen edge"
    private static let springAnimationDuration = MotionTokens.Duration.medium
    private var stashAnimationGeneration = 0
    private var spaceTransitionGeneration = 0
    private var pendingStashOriginalFrame: CGRect?
    private var frameAnimationGeneration = 0
    private var pendingFrameAnimationCompletion: (@MainActor () -> Void)?
    private var spaceTransitionTask: Task<Void, Never>?
    private var spaceTransitionSavedIgnoresMouseEvents: Bool?
    private var locateHaloTask: Task<Void, Never>?
    private var locateHaloPanel: NSPanel?
    private let topEdgeTrackpadMoveController = TopEdgeTrackpadMoveController()
    private var overlayPresentation: PanelOverlayPresentation = .standard
    private var pointerHoverTrackingArea: NSTrackingArea?

    var onClose: (@MainActor () -> Void)?
    var onFocusChange: (@MainActor (Bool) -> Void)?
    var onPointerHoverChange: (@MainActor (Bool) -> Void)?
    var zoomInAction: (@MainActor () -> Void)?
    var zoomOutAction: (@MainActor () -> Void)?
    var resetZoomAction: (@MainActor () -> Void)?
    var canZoomProvider: (@MainActor () -> Bool)?
    var currentZoomProvider: (@MainActor () -> Double)?
    var toggleCompactPiPModeAction: (@MainActor () -> Void)?
    var isCompactPiPModeEnabledProvider: (@MainActor () -> Bool)?
    var toggleGhostModeAction: (@MainActor () -> Void)?
    var isGhostModeEnabledProvider: (@MainActor () -> Bool)?
    var toggleScratchpadAction: (@MainActor () -> Void)?

    override var contentView: NSView? {
        didSet {
            if let oldView = oldValue, let pointerHoverTrackingArea {
                oldView.removeTrackingArea(pointerHoverTrackingArea)
                self.pointerHoverTrackingArea = nil
            }
            if let newView = contentView {
                let trackingArea = NSTrackingArea(
                    rect: .zero,
                    options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                    owner: self,
                    userInfo: nil
                )
                newView.addTrackingArea(trackingArea)
                pointerHoverTrackingArea = trackingArea
            }
        }
    }

    var isExpanded: Bool {
        styleMask.contains(.fullScreen) || isZoomed
    }

    var isTrackpadMoveActive: Bool {
        topEdgeTrackpadMoveController.isActive
    }

    var isInLiveResize: Bool {
        inLiveResize
    }

    override var canBecomeKey: Bool {
        true
    }

    override func becomeKey() {
        super.becomeKey()
        onFocusChange?(true)
    }

    override func resignKey() {
        super.resignKey()
        onFocusChange?(false)
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        onPointerHoverChange?(true)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onPointerHoverChange?(false)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, handleOverlayKeyEquivalent(event) {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    private func handleOverlayKeyEquivalent(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""

        if flags == .command || flags == [.command, .shift] {
            switch chars {
            case "=", "+":
                guard canZoomProvider?() == true else { return false }
                perchZoomIn(nil)
                return true
            case "-", "_":
                guard flags == .command, canZoomProvider?() == true else { return false }
                perchZoomOut(nil)
                return true
            case "0":
                guard flags == .command, canZoomProvider?() == true else { return false }
                perchResetZoom(nil)
                return true
            default:
                break
            }
        }

        if flags == [.command, .shift], chars == "n", toggleScratchpadAction != nil, isVisible {
            perchToggleScratchpad(nil)
            return true
        }

        if flags == [.command, .option], chars == "g", toggleGhostModeAction != nil, isVisible {
            perchToggleGhostMode(nil)
            return true
        }

        return false
    }

    @objc func perchToggleScratchpad(_ sender: Any?) {
        toggleScratchpadAction?()
    }

    @objc func perchZoomIn(_ sender: Any?) {
        zoomInAction?()
    }

    @objc func perchZoomOut(_ sender: Any?) {
        zoomOutAction?()
    }

    @objc func perchResetZoom(_ sender: Any?) {
        resetZoomAction?()
    }

    @objc func perchToggleCompactPiPMode(_ sender: Any?) {
        toggleCompactPiPModeAction?()
    }

    @objc func perchToggleGhostMode(_ sender: Any?) {
        toggleGhostModeAction?()
    }

    func applyOverlayPresentation(
        _ presentation: PanelOverlayPresentation,
        animated: Bool
    ) {
        overlayPresentation = presentation
        if spaceTransitionTask != nil || spaceTransitionSavedIgnoresMouseEvents != nil {
            spaceTransitionSavedIgnoresMouseEvents = presentation.ignoresMouseEvents
        } else if ignoresMouseEvents != presentation.ignoresMouseEvents {
            ignoresMouseEvents = presentation.ignoresMouseEvents
        }

        let targetAlpha = presentation.targetOpacity
        guard abs(alphaValue - targetAlpha) >= 0.001 else { return }
        guard animated,
              isVisible,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        else {
            alphaValue = targetAlpha
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = MotionTokens.Duration.quick
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            animator().alphaValue = targetAlpha
        }
    }

    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        if let targetView = responder as? NSView,
            let currentView = firstResponder as? NSView,
            currentView === targetView
                || (targetView is WKWebView && currentView.isDescendant(of: targetView))
        {
            return true
        }
        if responder == nil, firstResponder == nil || firstResponder === self {
            return true
        }
        return super.makeFirstResponder(responder)
    }

    override func sendEvent(_ event: NSEvent) {
        #if PERCH_DEVELOPER
        if event.type == .keyDown {
            super.sendEvent(event)
            // Measured after Perch has passed the key on, so it covers both the
            // wait for the main thread and Perch's own handling.
            if !event.isARepeat {
                DeveloperDiagnosticsLog.shared.recordKeyDelay(
                    eventTimestamp: event.timestamp,
                    stage: .perch
                )
            }
            return
        }
        #endif
        guard event.type == .scrollWheel,
            let contentView
        else {
            super.sendEvent(event)
            return
        }

        let phase = TopEdgeTrackpadMovePhase(appKitPhase: event.phase)
        let momentumPhase = TopEdgeTrackpadMovePhase(appKitPhase: event.momentumPhase)
        // Only a gesture's first event reads the visible frame, so skip the
        // NSScreen lookup for every other scroll event.
        let visibleFrame: CGRect? = if TopEdgeTrackpadMoveController.needsVisibleFrame(
            phase: phase,
            momentumPhase: momentumPhase
        ) {
            PanelFramePolicy.targetVisibleFrame(
                for: frame,
                from: NSScreen.screens.map(\.visibleFrame)
            )
        } else {
            nil
        }
        let input = TopEdgeTrackpadMoveInput(
            phase: phase,
            momentumPhase: momentumPhase,
            hasPreciseScrollingDeltas: event.hasPreciseScrollingDeltas,
            locationInContent: contentView.convert(event.locationInWindow, from: nil),
            contentBounds: contentView.bounds,
            isContentFlipped: contentView.isFlipped,
            isExpanded: topEdgeTrackpadMoveController.needsExpandedState(
                phase: phase,
                momentumPhase: momentumPhase
            ) && isExpanded,
            visibleFrame: visibleFrame,
            translation: CGSize(
                width: event.scrollingDeltaX,
                height: event.scrollingDeltaY
            )
        )
        guard !handleTopEdgeTrackpadMove(input) else { return }
        super.sendEvent(event)
    }

    @discardableResult
    func handleTopEdgeTrackpadMove(_ input: TopEdgeTrackpadMoveInput) -> Bool {
        switch topEdgeTrackpadMoveController.handle(input) {
        case .forward:
            return false
        case .consume:
            return true
        case let .move(translation, visibleFrame):
            let proposedFrame = frame.offsetBy(
                dx: translation.width,
                dy: translation.height
            )
            setFrame(
                PanelFramePolicy.clampedAllowingHorizontalOverhang(
                    proposedFrame,
                    visibleFrames: [visibleFrame],
                    displayFrame: screen?.frame
                ),
                display: isVisible
            )
            return true
        }
    }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        let unconstrainedHorizontally = PanelFramePolicy.preservingHorizontalOrigin(
            of: frameRect,
            in: super.constrainFrameRect(frameRect, to: screen)
        )
        guard let screen else { return unconstrainedHorizontally }
        return PanelFramePolicy.cappingHorizontalOverhang(
            unconstrainedHorizontally,
            displayFrame: screen.frame
        )
    }

    override func close() {
        if let onClose {
            onClose()
        } else {
            orderOut(nil)
        }
    }

    override func orderOut(_ sender: Any?) {
        topEdgeTrackpadMoveController.reset()
        cancelSpaceTransition()
        guard isVisible else { return }
        super.orderOut(sender)
    }

    func configureCloseButtonForStash() {
        guard let closeButton = standardWindowButton(.closeButton) else { return }
        closeButton.toolTip = Self.stashCloseButtonLabel
        closeButton.setAccessibilityLabel(Self.stashCloseButtonLabel)
        closeButton.setAccessibilityHelp(Self.stashCloseButtonHelp)
    }

    static func stashAnimationTargetFrame(
        from frame: CGRect,
        toward placement: PanelStashPlacement
    ) -> CGRect {
        PanelStashTransition.panelTargetFrame(from: frame, toward: placement)
    }

    /// A smooth ease-out that settles without overshoot, close to a critically
    /// damped spring. AppKit drives it in step with the display, so it stays
    /// smooth at 120 Hz.
    static func springTimingFunction() -> CAMediaTimingFunction {
        CAMediaTimingFunction(controlPoints: 0.2, 0.75, 0.3, 1)
    }

    func present() {
        if !NSApp.isActive {
            NSApp.activate(ignoringOtherApps: true)
        }
        if !isVisible || !isKeyWindow {
            makeKeyAndOrderFront(nil)
        }
    }

    func playSpaceTransition(
        _ animation: SpaceTransitionAnimation,
        completion: @escaping @MainActor () -> Void
    ) {
        spaceTransitionTask?.cancel()
        spaceTransitionGeneration &+= 1
        let generation = spaceTransitionGeneration
        guard isVisible else {
            completion()
            return
        }
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            restoreSpaceTransitionAppearance()
            completion()
            return
        }

        if spaceTransitionSavedIgnoresMouseEvents == nil {
            spaceTransitionSavedIgnoresMouseEvents = ignoresMouseEvents
        }
        ignoresMouseEvents = true
        spaceTransitionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await SpaceTransitionWindowAnimator.play(animation, on: [self])
            guard !Task.isCancelled, spaceTransitionGeneration == generation else { return }
            if case .hide = animation {
                SpaceTransitionWindowAnimator.apply(
                    SpaceTransitionMotionPolicy.departureFrame(
                        direction: animation.direction
                    ),
                    to: [self]
                )
            } else {
                restoreSpaceTransitionAppearance()
            }
            spaceTransitionTask = nil
            completion()
        }
    }

    func cancelSpaceTransition() {
        let hadTransition = spaceTransitionTask != nil
            || spaceTransitionSavedIgnoresMouseEvents != nil
        spaceTransitionGeneration &+= 1
        spaceTransitionTask?.cancel()
        spaceTransitionTask = nil
        guard hadTransition else { return }
        restoreSpaceTransitionAppearance()
    }

    private func restoreSpaceTransitionAppearance() {
        SpaceTransitionWindowAnimator.restore([self])
        if let spaceTransitionSavedIgnoresMouseEvents {
            ignoresMouseEvents = spaceTransitionSavedIgnoresMouseEvents
            self.spaceTransitionSavedIgnoresMouseEvents = nil
        }
    }

    func presentFromStash(
        placement: PanelStashPlacement,
        restoredFrame: CGRect,
        completion: @escaping @MainActor () -> Void
    ) {
        cancelFrameAnimation()
        cancelSpaceTransition()
        stashAnimationGeneration &+= 1
        let generation = stashAnimationGeneration
        let transitionFrame = Self.stashAnimationTargetFrame(
            from: restoredFrame,
            toward: placement
        )
        pendingStashOriginalFrame = restoredFrame
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            pendingStashOriginalFrame = nil
            setFrame(restoredFrame, display: false)
            unfreezeContent()
            present()
            completion()
            return
        }

        // Lay the page out once at its final size and drive motion on the GPU
        // layer so WindowServer is not flooded with 120 Hz setFrame/alpha IPC.
        freezeContent(forFrame: restoredFrame)
        if frame != restoredFrame {
            setFrame(restoredFrame, display: false)
        }
        alphaValue = overlayPresentation.targetOpacity
        let startTransform = Self.stashLayerTransform(
            from: restoredFrame,
            to: transitionFrame
        )
        applyStashLayerState(transform: startTransform, opacity: 0)
        present()
        animateStashLayer(
            toTransform: CATransform3DIdentity,
            opacity: 1,
            duration: PanelStashTransition.duration,
            timingFunction: PanelStashTransition.timingFunction()
        ) { [weak self] in
            guard let self,
                self.stashAnimationGeneration == generation
            else {
                return
            }
            self.pendingStashOriginalFrame = nil
            if self.frame != restoredFrame {
                self.setFrame(restoredFrame, display: false)
            }
            self.resetStashLayerAppearance()
            self.unfreezeContent()
            self.alphaValue = self.overlayPresentation.targetOpacity
            completion()
        }
    }

    func presentForPullReveal(at frame: CGRect) {
        cancelSpaceTransition()
        cancelPendingStashDismissal()
        cancelFrameAnimation()
        if self.frame != frame {
            setFrame(frame, display: false)
        }
        alphaValue = overlayPresentation.targetOpacity
        if !isVisible {
            orderFrontRegardless()
        }
    }

    func pulseLocateHalo() {
        locateHaloTask?.cancel()
        removeLocateHalo()

        let haloInset: CGFloat = 11
        let haloPanel = NSPanel(
            contentRect: frame.insetBy(dx: -haloInset, dy: -haloInset),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        haloPanel.isOpaque = false
        haloPanel.backgroundColor = .clear
        haloPanel.hasShadow = false
        haloPanel.ignoresMouseEvents = true
        haloPanel.hidesOnDeactivate = false
        haloPanel.isReleasedWhenClosed = false
        haloPanel.collectionBehavior = collectionBehavior
        let hostingView = NSHostingView(rootView: LocateHaloView())
        hostingView.wantsLayer = true
        haloPanel.contentView = hostingView
        haloPanel.alphaValue = 1
        let reducesMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if let haloLayer = hostingView.layer {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            haloLayer.opacity = reducesMotion ? 1 : 0
            CATransaction.commit()
        }
        addChildWindow(haloPanel, ordered: .above)
        locateHaloPanel = haloPanel

        locateHaloTask = Task { @MainActor [weak self, weak haloPanel] in
            guard let self, let haloPanel else { return }
            if reducesMotion {
                try? await Task.sleep(for: .milliseconds(
                    Int(MotionTokens.Duration.fast * 1000)
                ))
            } else {
                await Self.animateLayerOpacity(
                    of: haloPanel.contentView?.layer,
                    to: 1,
                    duration: MotionTokens.Duration.micro,
                    timingFunction: CAMediaTimingFunction(name: .easeOut)
                )
                try? await Task.sleep(for: .milliseconds(
                    Int(MotionTokens.Duration.quick * 1000)
                ))
                guard !Task.isCancelled else { return }
                await Self.animateLayerOpacity(
                    of: haloPanel.contentView?.layer,
                    to: 0,
                    duration: MotionTokens.Duration.quick,
                    timingFunction: CAMediaTimingFunction(name: .easeIn)
                )
            }
            guard !Task.isCancelled else { return }
            self.removeLocateHalo()
        }
    }

    func orderOut() {
        orderOut(nil)
    }

    func restoreFromExpandedState() {
        if styleMask.contains(.fullScreen) {
            toggleFullScreen(nil)
        } else if isZoomed {
            performZoom(nil)
        }
    }

    func cancelPendingStashDismissal() {
        stashAnimationGeneration &+= 1
        cancelFrameAnimation()
        cancelSpaceTransition()
        resetStashLayerAppearance()
        guard let pendingStashOriginalFrame else {
            unfreezeContent()
            alphaValue = overlayPresentation.targetOpacity
            return
        }
        self.pendingStashOriginalFrame = nil
        if frame != pendingStashOriginalFrame {
            setFrame(pendingStashOriginalFrame, display: false)
        }
        unfreezeContent()
        alphaValue = overlayPresentation.targetOpacity
    }

    private var contentContainer: PanelContentContainerView? {
        contentView as? PanelContentContainerView
    }

    /// True while a stash animation holds the content at a fixed size.
    var isContentFrozen: Bool {
        contentContainer?.isContentFrozen ?? false
    }

    /// Holds the content at the size it has when the panel's frame is `frame`.
    private func freezeContent(forFrame frame: CGRect) {
        contentContainer?.freezeContent(at: contentRect(forFrameRect: frame).size)
    }

    private func unfreezeContent() {
        contentContainer?.unfreezeContent()
    }

    override func setFrame(_ frame: CGRect, display: Bool, animate: Bool) {
        setFrame(frame, display: display, animate: animate, completion: {})
    }

    func setFrame(
        _ frame: CGRect,
        display: Bool,
        animate: Bool,
        completion: @escaping @MainActor () -> Void
    ) {
        cancelFrameAnimation()
        guard animate,
            !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
            frame != self.frame
        else {
            setFrame(frame, display: display)
            completion()
            return
        }

        frameAnimationGeneration &+= 1
        let generation = frameAnimationGeneration
        pendingFrameAnimationCompletion = completion
        let displayDuringAnimation = display && frame.size != self.frame.size
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.springAnimationDuration
            context.timingFunction = Self.springTimingFunction()
            animator().setFrame(frame, display: displayDuringAnimation)
        } completionHandler: { [weak self] in
            let finish: @MainActor () -> Void = { [weak self] in
                guard let self,
                    self.frameAnimationGeneration == generation,
                    let completion = self.pendingFrameAnimationCompletion
                else {
                    return
                }
                self.pendingFrameAnimationCompletion = nil
                if self.frame != frame {
                    self.setFrame(frame, display: display)
                }
                completion()
            }
            if Thread.isMainThread {
                MainActor.assumeIsolated { finish() }
            } else {
                Task { @MainActor in finish() }
            }
        }
    }

    /// Stops an in-flight frame animation where it is and always runs its
    /// completion, so a caller is never left waiting on an animation that
    /// ended early (for example, a programmatic-frame flag that would stay
    /// set and make later user moves look programmatic).
    func cancelFrameAnimation() {
        guard let completion = pendingFrameAnimationCompletion else { return }
        frameAnimationGeneration &+= 1
        pendingFrameAnimationCompletion = nil
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            animator().setFrame(self.frame, display: false)
        }
        completion()
    }

    var isAnimatingFrame: Bool {
        pendingFrameAnimationCompletion != nil
    }

    private func removeLocateHalo() {
        guard let locateHaloPanel else { return }
        if childWindows?.contains(where: { $0 === locateHaloPanel }) == true {
            removeChildWindow(locateHaloPanel)
        }
        locateHaloPanel.orderOut(nil)
        self.locateHaloPanel = nil
    }

    func dismissForStash(
        toward placement: PanelStashPlacement,
        restoring restoreFrame: CGRect,
        completion: @escaping @MainActor () -> Void
    ) {
        cancelFrameAnimation()
        cancelSpaceTransition()
        stashAnimationGeneration &+= 1
        let generation = stashAnimationGeneration
        pendingStashOriginalFrame = restoreFrame
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            pendingStashOriginalFrame = nil
            orderOut()
            setFrame(restoreFrame, display: false)
            unfreezeContent()
            completion()
            return
        }

        // The page is about to be hidden, so don't lay it out for the shrinking frames.
        // An interrupted restore already holds it at its full size; keep that.
        if !isContentFrozen {
            freezeContent(forFrame: frame)
        }
        let targetFrame = Self.stashAnimationTargetFrame(from: frame, toward: placement)
        let targetTransform = Self.stashLayerTransform(from: frame, to: targetFrame)
        animateStashLayer(
            toTransform: targetTransform,
            opacity: 0,
            duration: PanelStashTransition.duration,
            timingFunction: PanelStashTransition.timingFunction()
        ) { [weak self] in
            guard let self else { return }
            guard self.stashAnimationGeneration == generation else {
                return
            }
            self.pendingStashOriginalFrame = nil
            self.orderOut(nil)
            self.resetStashLayerAppearance()
            if self.frame != restoreFrame {
                self.setFrame(restoreFrame, display: false)
            }
            self.unfreezeContent()
            self.alphaValue = self.overlayPresentation.targetOpacity
            completion()
        }
    }

    private func stashAnimationLayer() -> CALayer? {
        guard let view = contentView?.superview ?? contentView else { return nil }
        view.wantsLayer = true
        return view.layer
    }

    private static func stashLayerTransform(
        from baseFrame: CGRect,
        to targetFrame: CGRect
    ) -> CATransform3D {
        guard baseFrame.width > 0, baseFrame.height > 0 else {
            return CATransform3DIdentity
        }
        let scaleX = targetFrame.width / baseFrame.width
        let scaleY = targetFrame.height / baseFrame.height
        let dx = targetFrame.minX - baseFrame.minX
        let dy = targetFrame.minY - baseFrame.minY
        var transform = CATransform3DMakeTranslation(dx, dy, 0)
        transform = CATransform3DScale(transform, scaleX, scaleY, 1)
        return transform
    }

    private func applyStashLayerState(transform: CATransform3D, opacity: Float) {
        guard let layer = stashAnimationLayer() else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAnimation(forKey: "perchStashTransform")
        layer.removeAnimation(forKey: "perchStashOpacity")
        layer.transform = transform
        layer.opacity = opacity
        CATransaction.commit()
    }

    private func resetStashLayerAppearance() {
        applyStashLayerState(transform: CATransform3DIdentity, opacity: 1)
    }

    private func animateStashLayer(
        toTransform targetTransform: CATransform3D,
        opacity: Float,
        duration: TimeInterval,
        timingFunction: CAMediaTimingFunction,
        completion: @escaping @MainActor () -> Void
    ) {
        guard let layer = stashAnimationLayer() else {
            completion()
            return
        }
        CATransaction.begin()
        CATransaction.setAnimationDuration(duration)
        CATransaction.setAnimationTimingFunction(timingFunction)
        CATransaction.setCompletionBlock {
            if Thread.isMainThread {
                MainActor.assumeIsolated { completion() }
            } else {
                Task { @MainActor in completion() }
            }
        }
        let transformAnimation = CABasicAnimation(keyPath: "transform")
        transformAnimation.fromValue = layer.presentation()?.transform ?? layer.transform
        transformAnimation.toValue = targetTransform
        transformAnimation.duration = duration
        transformAnimation.timingFunction = timingFunction
        layer.transform = targetTransform
        layer.add(transformAnimation, forKey: "perchStashTransform")

        let opacityAnimation = CABasicAnimation(keyPath: "opacity")
        opacityAnimation.fromValue = layer.presentation()?.opacity ?? layer.opacity
        opacityAnimation.toValue = opacity
        opacityAnimation.duration = duration
        opacityAnimation.timingFunction = timingFunction
        layer.opacity = opacity
        layer.add(opacityAnimation, forKey: "perchStashOpacity")
        CATransaction.commit()
    }

    private static func animateLayerOpacity(
        of layer: CALayer?,
        to opacity: Float,
        duration: TimeInterval,
        timingFunction: CAMediaTimingFunction
    ) async {
        guard let layer else { return }
        await withCheckedContinuation { continuation in
            CATransaction.begin()
            CATransaction.setAnimationDuration(duration)
            CATransaction.setAnimationTimingFunction(timingFunction)
            CATransaction.setCompletionBlock {
                continuation.resume()
            }
            let animation = CABasicAnimation(keyPath: "opacity")
            animation.fromValue = layer.presentation()?.opacity ?? layer.opacity
            animation.toValue = opacity
            animation.duration = duration
            animation.timingFunction = timingFunction
            layer.opacity = opacity
            layer.add(animation, forKey: "perchHaloOpacity")
            CATransaction.commit()
        }
    }
}

private struct LocateHaloView: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
            .stroke(Color.primary.opacity(0.12), lineWidth: 1)
            .shadow(color: Color.primary.opacity(0.24), radius: 7)
            .padding(10)
            .accessibilityHidden(true)
    }
}

extension KeyCapablePiPPanel {
    override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(perchZoomIn(_:)):
            guard canZoomProvider?() == true else { return false }
            let zoom = currentZoomProvider?() ?? PageZoomPolicy.defaultZoom
            return zoom < PageZoomPolicy.maximumZoom - PageZoomPolicy.equalityTolerance
        case #selector(perchZoomOut(_:)):
            guard canZoomProvider?() == true else { return false }
            let zoom = currentZoomProvider?() ?? PageZoomPolicy.defaultZoom
            return zoom > PageZoomPolicy.minimumZoom + PageZoomPolicy.equalityTolerance
        case #selector(perchResetZoom(_:)):
            guard canZoomProvider?() == true else { return false }
            let zoom = currentZoomProvider?() ?? PageZoomPolicy.defaultZoom
            return !PageZoomPolicy.isDefault(zoom)
        case #selector(perchToggleCompactPiPMode(_:)):
            menuItem.state = isCompactPiPModeEnabledProvider?() == true ? .on : .off
            return toggleCompactPiPModeAction != nil
        case #selector(perchToggleGhostMode(_:)):
            menuItem.state = isGhostModeEnabledProvider?() == true ? .on : .off
            return toggleGhostModeAction != nil && isVisible
        default:
            return super.validateMenuItem(menuItem)
        }
    }
}
