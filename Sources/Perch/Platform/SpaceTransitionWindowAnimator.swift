import AppKit
import QuartzCore

@MainActor
enum SpaceTransitionWindowAnimator {
    static func apply(
        _ frame: SpaceTransitionMotionPolicy.VisualFrame,
        to windows: [NSWindow]
    ) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for window in windows {
            if let layer = chromeLayer(for: window) {
                layer.removeAnimation(forKey: "perchSpaceOpacity")
                layer.removeAnimation(forKey: "perchSpaceTransform")
                layer.opacity = Float(frame.opacity)
                if !window.styleMask.contains(.titled) {
                    layer.transform = transform(for: frame)
                }
            } else {
                window.alphaValue = frame.opacity
            }
        }
        CATransaction.commit()
    }

    static func animate(
        _ windows: [NSWindow],
        to frame: SpaceTransitionMotionPolicy.VisualFrame,
        duration: TimeInterval,
        timingFunction: CAMediaTimingFunction
    ) async {
        guard !windows.isEmpty else { return }
        await withCheckedContinuation { continuation in
            CATransaction.begin()
            CATransaction.setAnimationDuration(duration)
            CATransaction.setAnimationTimingFunction(timingFunction)
            CATransaction.setCompletionBlock {
                continuation.resume()
            }
            for window in windows {
                guard let layer = chromeLayer(for: window) else {
                    window.alphaValue = frame.opacity
                    continue
                }
                let opacityAnimation = CABasicAnimation(keyPath: "opacity")
                opacityAnimation.fromValue = layer.presentation()?.opacity ?? layer.opacity
                opacityAnimation.toValue = Float(frame.opacity)
                opacityAnimation.duration = duration
                opacityAnimation.timingFunction = timingFunction
                layer.opacity = Float(frame.opacity)
                layer.add(opacityAnimation, forKey: "perchSpaceOpacity")

                guard !window.styleMask.contains(.titled) else { continue }
                let targetTransform = transform(for: frame)
                let transformAnimation = CABasicAnimation(keyPath: "transform")
                transformAnimation.fromValue = layer.presentation()?.transform ?? layer.transform
                transformAnimation.toValue = targetTransform
                transformAnimation.duration = duration
                transformAnimation.timingFunction = timingFunction
                layer.transform = targetTransform
                layer.add(transformAnimation, forKey: "perchSpaceTransform")
            }
            CATransaction.commit()
        }
    }

    static func restore(_ windows: [NSWindow]) {
        apply(SpaceTransitionMotionPolicy.restFrame, to: windows)
    }

    static func play(
        _ animation: SpaceTransitionAnimation,
        on windows: [NSWindow]
    ) async {
        let windows = windows.filter(\.isVisible)
        guard !windows.isEmpty else { return }

        switch animation {
        case let .hide(direction):
            await animate(
                windows,
                to: SpaceTransitionMotionPolicy.departureFrame(direction: direction),
                duration: SpaceTransitionMotionPolicy.departureDuration,
                timingFunction: CAMediaTimingFunction(name: .easeIn)
            )
        case let .show(direction):
            apply(
                SpaceTransitionMotionPolicy.arrivalStartFrame(direction: direction),
                to: windows
            )
            await animate(
                windows,
                to: SpaceTransitionMotionPolicy.restFrame,
                duration: SpaceTransitionMotionPolicy.arrivalDuration,
                timingFunction: arrivalTimingFunction
            )
            restore(windows)
        case let .hideThenShow(direction):
            await play(.hide(direction), on: windows)
            guard !Task.isCancelled else { return }
            await play(.show(direction), on: windows)
        }
    }

    private static var arrivalTimingFunction: CAMediaTimingFunction {
        CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)
    }

    private static func chromeLayer(for window: NSWindow) -> CALayer? {
        guard let chrome = window.contentView?.superview ?? window.contentView else { return nil }
        chrome.wantsLayer = true
        return chrome.layer
    }

    private static func transform(
        for frame: SpaceTransitionMotionPolicy.VisualFrame
    ) -> CATransform3D {
        CATransform3DMakeTranslation(frame.translationX, 0, 0)
    }
}
