import AppKit
import WebKit

/// Hosts the PiP panel's content and can hold it at a fixed size while the
/// panel's frame animates.
///
/// The stash and restore animations shrink and grow the window. Left alone,
/// the content resizes with it on every frame, so the Notion page lays itself
/// out again 15 to 30 times in a quarter of a second, for sizes nobody reads.
/// While frozen, the content keeps one size, stays centered, and is clipped to
/// the window, so the page is laid out once.
@MainActor
final class PanelContentContainerView: NSView {
    private(set) var content: NSView
    private(set) var frozenContentSize: CGSize?

    init(content: NSView) {
        self.content = content
        super.init(frame: content.frame)
        clipsToBounds = true
        autoresizesSubviews = false
        content.autoresizingMask = []
        addSubview(content)
        layoutContent()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("PanelContentContainerView is created in code")
    }

    var isContentFrozen: Bool {
        frozenContentSize != nil
    }

    /// Replaces the hosted root view while keeping the container's current
    /// geometry and freeze state intact.
    func swapContent(to newContent: NSView) {
        guard content !== newContent else { return }
        content.removeFromSuperview()
        content = newContent
        newContent.autoresizingMask = []
        addSubview(newContent)
        layoutContent()
    }

    /// Holds the content at `size`, centered, until `unfreezeContent()`.
    func freezeContent(at size: CGSize) {
        frozenContentSize = size
        layoutContent()
    }

    /// Lets the content fill the container again.
    func unfreezeContent() {
        guard frozenContentSize != nil else { return }
        frozenContentSize = nil
        layoutContent()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        layoutContent()
    }

    override func layout() {
        super.layout()
        layoutContent()
    }

    private func layoutContent() {
        let size = frozenContentSize ?? bounds.size
        let frame = CGRect(
            x: (bounds.minX + (bounds.width - size.width) / 2).rounded(),
            y: (bounds.minY + (bounds.height - size.height) / 2).rounded(),
            width: size.width,
            height: size.height
        )
        if content.frame != frame {
            content.frame = frame
        }
    }
}

/// Hosts the active and parked `WKWebView` instances from Perch's hot LRU pool
/// so switching between pooled pages only toggles view visibility instead of
/// tearing down and re-attaching WebKit layer trees.
@MainActor
final class PanelWebViewHostView: NSView {
    private(set) var activeWebView: WKWebView?
    private(set) var hostedWebViews: [WKWebView] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        clipsToBounds = true
        autoresizesSubviews = false
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("PanelWebViewHostView is created in code")
    }

    /// Synchronizes the mounted pool views and swaps visibility to `activeWebView`.
    func update(activeWebView: WKWebView?, pooledWebViews: [WKWebView]) {
        var desired: [WKWebView] = []
        var seen: Set<ObjectIdentifier> = []
        for view in pooledWebViews where seen.insert(ObjectIdentifier(view)).inserted {
            desired.append(view)
        }
        if let activeWebView, seen.insert(ObjectIdentifier(activeWebView)).inserted {
            desired.append(activeWebView)
        }

        let desiredSet = Set(desired.map(ObjectIdentifier.init))
        for existing in hostedWebViews where !desiredSet.contains(ObjectIdentifier(existing)) {
            if existing.superview === self {
                existing.removeFromSuperview()
            }
        }

        for view in desired {
            if view.superview !== self {
                view.autoresizingMask = []
                view.frame = bounds
                addSubview(view)
            }
        }

        self.activeWebView = activeWebView
        hostedWebViews = desired

        for view in desired {
            let isActive = view === activeWebView
            if isActive, view.frame != bounds {
                view.frame = bounds
            }
            if view.isHidden == isActive {
                view.isHidden = !isActive
            }
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        layoutActiveWebView()
    }

    override func layout() {
        super.layout()
        layoutActiveWebView()
    }

    private func layoutActiveWebView() {
        guard let activeWebView, activeWebView.frame != bounds else { return }
        activeWebView.frame = bounds
    }
}
