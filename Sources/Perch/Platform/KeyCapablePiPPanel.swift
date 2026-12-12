import AppKit
import QuartzCore
import SwiftUI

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

    var onClose: (@MainActor () -> Void)?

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
        NSApp.activate(ignoringOtherApps: true)
        makeKeyAndOrderFront(nil)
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

        // Lay the page out once at its final size instead of on every frame.
        freezeContent(forFrame: restoredFrame)
        setFrame(transitionFrame, display: false)
        alphaValue = 0
        present()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = PanelStashTransition.duration
            context.timingFunction = PanelStashTransition.timingFunction()
            animator().setFrame(restoredFrame, display: true)
            animator().alphaValue = 1
        } completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self,
                    stashAnimationGeneration == generation
                else {
                    return
                }
                pendingStashOriginalFrame = nil
                setFrame(restoredFrame, display: false)
                unfreezeContent()
                alphaValue = 1
                completion()
            }
        }
    }

    func presentForPullReveal(at frame: CGRect) {
        cancelSpaceTransition()
        cancelPendingStashDismissal()
        cancelFrameAnimation()
        setFrame(frame, display: false)
        alphaValue = 1
        orderFrontRegardless()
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
        haloPanel.contentView = NSHostingView(rootView: LocateHaloView())
        haloPanel.alphaValue = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 1 : 0
        addChildWindow(haloPanel, ordered: .above)
        locateHaloPanel = haloPanel

        let reducesMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        locateHaloTask = Task { @MainActor [weak self, weak haloPanel] in
            guard let self, let haloPanel else { return }
            if reducesMotion {
                try? await Task.sleep(for: .milliseconds(
                    Int(MotionTokens.Duration.fast * 1000)
                ))
            } else {
                await NSAnimationContext.runAnimationGroup { context in
                    context.duration = MotionTokens.Duration.micro
                    context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    haloPanel.animator().alphaValue = 1
                }
                try? await Task.sleep(for: .milliseconds(
                    Int(MotionTokens.Duration.quick * 1000)
                ))
                guard !Task.isCancelled else { return }
                await NSAnimationContext.runAnimationGroup { context in
                    context.duration = MotionTokens.Duration.quick
                    context.timingFunction = CAMediaTimingFunction(name: .easeIn)
                    haloPanel.animator().alphaValue = 0
                }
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
        guard let pendingStashOriginalFrame else {
            unfreezeContent()
            alphaValue = 1
            return
        }
        self.pendingStashOriginalFrame = nil
        setFrame(pendingStashOriginalFrame, display: false)
        unfreezeContent()
        alphaValue = 1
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
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.springAnimationDuration
            context.timingFunction = Self.springTimingFunction()
            animator().setFrame(frame, display: display)
        } completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self,
                    frameAnimationGeneration == generation,
                    let completion = pendingFrameAnimationCompletion
                else {
                    return
                }
                pendingFrameAnimationCompletion = nil
                setFrame(frame, display: display)
                completion()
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
        NSAnimationContext.runAnimationGroup { context in
            context.duration = PanelStashTransition.duration
            context.timingFunction = PanelStashTransition.timingFunction()
            animator().setFrame(
                Self.stashAnimationTargetFrame(from: frame, toward: placement),
                display: true
            )
            animator().alphaValue = 0
        } completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard stashAnimationGeneration == generation else {
                    return
                }
                self.pendingStashOriginalFrame = nil
                self.orderOut(nil)
                self.setFrame(restoreFrame, display: false)
                self.unfreezeContent()
                self.alphaValue = 1
                completion()
            }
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
