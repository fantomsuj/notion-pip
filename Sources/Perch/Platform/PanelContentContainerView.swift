import AppKit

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
    let content: NSView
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
