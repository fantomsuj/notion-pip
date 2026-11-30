import AppKit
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
