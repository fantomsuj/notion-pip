import AppKit
import WebKit
import XCTest
@testable import Perch

@MainActor
final class PageZoomTests: XCTestCase {
    func testPageZoomPolicyStepsClampingAndFormatting() {
        XCTAssertEqual(PageZoomPolicy.zoomOut(from: 1.0), 0.85, accuracy: 0.0001)
        XCTAssertEqual(PageZoomPolicy.zoomOut(from: 0.85), 0.75, accuracy: 0.0001)
        XCTAssertEqual(PageZoomPolicy.zoomOut(from: 0.50), 0.50, accuracy: 0.0001)

        XCTAssertEqual(PageZoomPolicy.zoomIn(from: 1.0), 1.15, accuracy: 0.0001)
        XCTAssertEqual(PageZoomPolicy.zoomIn(from: 1.75), 2.00, accuracy: 0.0001)
        XCTAssertEqual(PageZoomPolicy.zoomIn(from: 2.00), 2.00, accuracy: 0.0001)

        XCTAssertEqual(PageZoomPolicy.clamped(.nan), 1.0, accuracy: 0.0001)
        XCTAssertEqual(PageZoomPolicy.clamped(.infinity), 1.0, accuracy: 0.0001)
        XCTAssertEqual(PageZoomPolicy.clamped(0.10), 0.50, accuracy: 0.0001)
        XCTAssertEqual(PageZoomPolicy.clamped(4.50), 2.00, accuracy: 0.0001)

        XCTAssertTrue(PageZoomPolicy.isDefault(1.0))
        XCTAssertFalse(PageZoomPolicy.isDefault(0.85))
        XCTAssertEqual(PageZoomPolicy.percentageLabel(for: 0.85), "85%")
        XCTAssertEqual(PageZoomPolicy.percentageLabel(for: 1.0), "100%")
        XCTAssertEqual(
            PageZoomPolicy.destinationKey(pageID: "ABCDEF1234"),
            "notion:abcdef1234"
        )
    }

    func testPageZoomStorePersistsPrunesAndClearsDefaultValues() throws {
        let suiteName = "PageZoomTests.Store.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var now = Date(timeIntervalSinceReferenceDate: 1_000)
        let store = PageZoomStore(defaults: defaults, maximumEntries: 2, clock: { now })

        store.setZoom(0.85, for: "notion:a")
        now.addTimeInterval(10)
        store.setZoom(1.25, for: "notion:b")
        now.addTimeInterval(10)
        store.setZoom(0.75, for: "notion:c")

        let reloaded = PageZoomStore(defaults: defaults, maximumEntries: 2)
        XCTAssertEqual(reloaded.zoom(for: "notion:a"), 1.0, accuracy: 0.0001)
        XCTAssertEqual(reloaded.zoom(for: "notion:b"), 1.25, accuracy: 0.0001)
        XCTAssertEqual(reloaded.zoom(for: "notion:c"), 0.75, accuracy: 0.0001)

        reloaded.setZoom(1.0, for: "notion:b")
        let afterReset = PageZoomStore(defaults: defaults, maximumEntries: 2)
        XCTAssertEqual(afterReset.zoom(for: "notion:b"), 1.0, accuracy: 0.0001)
        XCTAssertEqual(afterReset.zoom(for: "notion:c"), 0.75, accuracy: 0.0001)
    }

    func testNotionWebSessionAppliesPerDestinationZoomAndCompactPiPStyle() throws {
        let suiteName = "PageZoomTests.Session.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let zoomStore = PageZoomStore(defaults: defaults)
        var styleCalls: [(WKWebView, Bool)] = []
        let session = NotionWebSession(
            loadRequest: { _, _ in },
            pageZoomStore: zoomStore,
            compactPiPModeEnabled: true,
            compactPiPStyleApplicator: { webView, enabled in
                styleCalls.append((webView, enabled))
            }
        )
        session.panelDidShow()

        let page1 = try makePage(id: firstPageID, title: "Page One")
        let page2 = try makePage(id: secondPageID, title: "Page Two")
        let customPin = try CustomPinnedURL(validatingString: "canvas.example.edu/courses/1")

        session.activate(page: page1)
        let webView = try XCTUnwrap(session.webView)
        XCTAssertTrue(session.canZoom)
        XCTAssertEqual(session.currentPageZoom, 1.0, accuracy: 0.0001)

        session.zoomOut()
        XCTAssertEqual(session.currentPageZoom, 0.85, accuracy: 0.0001)
        XCTAssertEqual(Double(webView.pageZoom), 0.85, accuracy: 0.0001)
        XCTAssertEqual(session.zoomFeedbackToken, 1)

        session.activate(page: page2)
        XCTAssertEqual(session.currentPageZoom, 1.0, accuracy: 0.0001)
        XCTAssertEqual(Double(try XCTUnwrap(session.webView).pageZoom), 1.0, accuracy: 0.0001)

        session.activate(customURL: customPin)
        session.zoomIn()
        XCTAssertEqual(session.currentPageZoom, 1.15, accuracy: 0.0001)
        XCTAssertEqual(Double(try XCTUnwrap(session.webView).pageZoom), 1.15, accuracy: 0.0001)

        session.activate(page: page1)
        XCTAssertEqual(session.currentPageZoom, 0.85, accuracy: 0.0001)
        XCTAssertEqual(Double(try XCTUnwrap(session.webView).pageZoom), 0.85, accuracy: 0.0001)

        session.resetZoom()
        XCTAssertEqual(session.currentPageZoom, 1.0, accuracy: 0.0001)
        XCTAssertEqual(Double(try XCTUnwrap(session.webView).pageZoom), 1.0, accuracy: 0.0001)

        styleCalls.removeAll()
        session.setCompactPiPModeEnabled(false)
        XCTAssertFalse(session.compactPiPModeEnabled)
        XCTAssertEqual(styleCalls.count, session.webViewPoolCount)
        XCTAssertTrue(styleCalls.allSatisfy { $0.1 == false })

        styleCalls.removeAll()
        session.setCompactPiPModeEnabled(true)
        XCTAssertTrue(session.compactPiPModeEnabled)
        XCTAssertEqual(styleCalls.count, session.webViewPoolCount)
        XCTAssertTrue(styleCalls.allSatisfy { $0.1 == true })
    }
}
