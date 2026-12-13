import AppKit
import WebKit
import XCTest
@testable import Perch

@MainActor
final class PanelContentContainerViewTests: XCTestCase {
    func testContentFillsTheContainerAsItResizes() {
        let content = NSView(frame: CGRect(x: 0, y: 0, width: 400, height: 500))
        let container = PanelContentContainerView(content: content)

        XCTAssertEqual(container.frame.size, CGSize(width: 400, height: 500))
        XCTAssertEqual(content.frame, container.bounds)

        container.setFrameSize(CGSize(width: 520, height: 640))

        XCTAssertEqual(content.frame, CGRect(x: 0, y: 0, width: 520, height: 640))
        XCTAssertFalse(container.isContentFrozen)
    }

    func testFrozenContentKeepsItsSizeAndStaysCenteredWhileTheContainerShrinks() {
        let content = NSView(frame: CGRect(x: 0, y: 0, width: 400, height: 500))
        let container = PanelContentContainerView(content: content)

        container.freezeContent(at: CGSize(width: 400, height: 500))
        container.setFrameSize(CGSize(width: 352, height: 470))

        XCTAssertTrue(container.isContentFrozen)
        XCTAssertEqual(content.frame, CGRect(x: -24, y: -15, width: 400, height: 500))
        XCTAssertTrue(container.clipsToBounds)
    }

    func testFreezingAtALargerSizeLaysContentOutOnceBeforeTheContainerGrows() {
        let content = ResizeCountingView(frame: CGRect(x: 0, y: 0, width: 352, height: 470))
        let container = PanelContentContainerView(content: content)
        content.resizeCount = 0

        container.freezeContent(at: CGSize(width: 400, height: 500))
        for width in stride(from: CGFloat(352), through: 400, by: 4) {
            container.setFrameSize(CGSize(width: width, height: 470 + (width - 352) * 0.625))
        }
        container.unfreezeContent()

        XCTAssertEqual(content.resizeCount, 1)
        XCTAssertEqual(content.frame, CGRect(x: 0, y: 0, width: 400, height: 500))
        XCTAssertFalse(container.isContentFrozen)
    }

    func testUnfreezingFitsContentToTheCurrentContainerSize() {
        let content = NSView(frame: CGRect(x: 0, y: 0, width: 400, height: 500))
        let container = PanelContentContainerView(content: content)

        container.freezeContent(at: CGSize(width: 400, height: 500))
        container.setFrameSize(CGSize(width: 300, height: 420))
        container.unfreezeContent()
        container.unfreezeContent()

        XCTAssertEqual(content.frame, CGRect(x: 0, y: 0, width: 300, height: 420))
    }

    func testSwapContentPreservesGeometryAndFreezeState() {
        let first = NSView(frame: CGRect(x: 0, y: 0, width: 400, height: 500))
        let second = NSView(frame: .zero)
        let container = PanelContentContainerView(content: first)

        container.freezeContent(at: CGSize(width: 400, height: 500))
        container.setFrameSize(CGSize(width: 352, height: 470))
        container.swapContent(to: second)

        XCTAssertNil(first.superview)
        XCTAssertIdentical(container.content, second)
        XCTAssertIdentical(second.superview, container)
        XCTAssertTrue(container.isContentFrozen)
        XCTAssertEqual(second.frame, CGRect(x: -24, y: -15, width: 400, height: 500))
    }

    func testPanelWebViewHostViewMountsPoolSwapsVisibilityAndRetiresEvictedViews() {
        let host = PanelWebViewHostView(frame: CGRect(x: 0, y: 0, width: 420, height: 560))
        let first = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let second = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())

        host.update(activeWebView: first, pooledWebViews: [first, second])

        XCTAssertIdentical(host.activeWebView, first)
        XCTAssertIdentical(first.superview, host)
        XCTAssertIdentical(second.superview, host)
        XCTAssertFalse(first.isHidden)
        XCTAssertTrue(second.isHidden)
        XCTAssertEqual(first.frame, host.bounds)

        host.setFrameSize(CGSize(width: 500, height: 640))
        XCTAssertEqual(first.frame, CGRect(x: 0, y: 0, width: 500, height: 640))

        // Swapping to the already-mounted second view keeps both attached and updates bounds.
        host.update(activeWebView: second, pooledWebViews: [first, second])
        XCTAssertIdentical(host.activeWebView, second)
        XCTAssertTrue(first.isHidden)
        XCTAssertFalse(second.isHidden)
        XCTAssertEqual(second.frame, CGRect(x: 0, y: 0, width: 500, height: 640))

        // Evicting `first` removes it from the host hierarchy while keeping `second` active.
        host.update(activeWebView: second, pooledWebViews: [second])
        XCTAssertNil(first.superview)
        XCTAssertIdentical(second.superview, host)
        XCTAssertFalse(second.isHidden)
    }
}

private final class ResizeCountingView: NSView {
    var resizeCount = 0

    override var frame: NSRect {
        didSet {
            if oldValue.size != frame.size {
                resizeCount += 1
            }
        }
    }
}
