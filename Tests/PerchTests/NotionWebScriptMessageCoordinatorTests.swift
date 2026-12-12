import Foundation
import WebKit
import XCTest
@testable import Perch

@MainActor
final class NotionWebScriptMessageCoordinatorTests: XCTestCase {
    func testInstallAndRemovalAdvanceGenerationAndOwnAllThreeBridges() {
        var removedControllers: [WKUserContentController] = []
        let coordinator = NotionWebScriptMessageCoordinator { controller in
            removedControllers.append(controller)
            NotionWebScriptMessageCoordinator.removeAllBridges(from: controller)
        }
        let firstController = WKUserContentController()
        let secondController = WKUserContentController()

        let firstGeneration = coordinator.install(in: firstController)

        XCTAssertEqual(firstGeneration, 1)
        XCTAssertEqual(coordinator.generation, 1)
        XCTAssertEqual(firstController.userScripts.count, 3)
        XCTAssertTrue(
            firstController.userScripts.allSatisfy {
                $0.injectionTime == .atDocumentStart && $0.isForMainFrameOnly
            }
        )
        XCTAssertTrue(firstController.userScripts[0].source.contains("beforeinput"))
        XCTAssertTrue(firstController.userScripts[1].source.contains("pagehide"))
        XCTAssertTrue(firstController.userScripts[2].source.contains("MutationObserver"))
        XCTAssertTrue(
            firstController.userScripts[2].source.contains("perchUsefulContent")
        )
        XCTAssertTrue(firstController.userScripts[2].source.contains("root !== candidate"))
        XCTAssertTrue(
            firstController.userScripts[2].source.contains("requestAnimationFrame(inspect)")
        )
        XCTAssertTrue(firstController.userScripts[2].source.contains("finish('ready')"))
        XCTAssertTrue(firstController.userScripts[2].source.contains("finish('timedOut')"))
        XCTAssertTrue(firstController.userScripts[2].source.contains("documentID"))
        XCTAssertTrue(firstController.userScripts[2].source.contains("window.clearTimeout(timeout)"))
        XCTAssertTrue(firstController.userScripts[2].source.contains("pagehide"))
        XCTAssertFalse(firstController.userScripts[2].source.contains("textContent"))
        XCTAssertFalse(firstController.userScripts[2].source.contains("innerText"))

        coordinator.remove(from: firstController)

        XCTAssertEqual(coordinator.generation, 2)
        XCTAssertTrue(firstController.userScripts.isEmpty)
        XCTAssertEqual(removedControllers.count, 1)
        XCTAssertTrue(removedControllers[0] === firstController)

        let secondGeneration = coordinator.install(in: secondController)

        XCTAssertEqual(secondGeneration, 3)
        XCTAssertEqual(coordinator.generation, 3)
        XCTAssertEqual(secondController.userScripts.count, 3)
    }

    func testUsefulContentBridgeAcceptsOnlyTrustedMainFrameStates() {
        let documentID = UUID()
        let readyBody: [String: Any] = [
            "state": "ready",
            "documentID": documentID.uuidString,
        ]
        for host in ["app.notion.com", "notion.com", "www.notion.com", "notion.so"] {
            XCTAssertEqual(
                NotionUsefulContentBridge.message(
                    from: readyBody,
                    isMainFrame: true,
                    scheme: "HTTPS",
                    host: host
                ),
                NotionUsefulContentMessage(state: .ready, documentID: documentID)
            )
        }
        XCTAssertEqual(
            NotionUsefulContentBridge.message(
                from: [
                    "state": "timedOut",
                    "documentID": documentID.uuidString,
                ],
                isMainFrame: true,
                scheme: "https",
                host: "www.notion.so"
            ),
            NotionUsefulContentMessage(state: .timedOut, documentID: documentID)
        )
        XCTAssertNil(
            NotionUsefulContentBridge.message(
                from: readyBody,
                isMainFrame: false,
                scheme: "https",
                host: "app.notion.com"
            )
        )
        XCTAssertNil(
            NotionUsefulContentBridge.message(
                from: readyBody,
                isMainFrame: true,
                scheme: "http",
                host: "app.notion.com"
            )
        )
        XCTAssertNil(
            NotionUsefulContentBridge.message(
                from: ["ready": true],
                isMainFrame: true,
                scheme: "https",
                host: "notion.example"
            )
        )
        XCTAssertNil(
            NotionUsefulContentBridge.message(
                from: [
                    "state": "unknown",
                    "documentID": documentID.uuidString,
                ],
                isMainFrame: true,
                scheme: "https",
                host: "notion.com"
            )
        )
        XCTAssertNil(
            NotionUsefulContentBridge.message(
                from: ["state": "ready", "documentID": "not-a-uuid"],
                isMainFrame: true,
                scheme: "https",
                host: "notion.com"
            )
        )
    }

    func testReadinessPausesWhileHiddenAndRequiresTwoFreshFrames() async throws {
        // Control frame delivery independently of whether the test window is onscreen.
        let probe = """
        (() => {
          const document = new EventTarget();
          const window = new EventTarget();
          const root = { isConnected: true, getBoundingClientRect: () => ({ width: 1, height: 1 }) };
          document.documentElement = root;
          document.querySelectorAll = () => [root];
          window.getComputedStyle = () => ({});
          window.crypto = { randomUUID: () => 'test' };
          const states = [];
          window.webkit = { messageHandlers: { perchUsefulContent: {
            postMessage: message => states.push(message.state)
          } } };
          let frame, timer, observing = false;
          window.requestAnimationFrame = fn => (frame = fn);
          window.cancelAnimationFrame = () => frame = null;
          window.setTimeout = fn => (timer = fn);
          window.clearTimeout = () => timer = null;
          class MutationObserver {
            observe() { observing = true; }
            disconnect() { observing = false; }
          }
          const hide = hidden => {
            document.hidden = hidden;
            document.dispatchEvent(new Event('visibilitychange'));
          };
          \(NotionWebScriptMessageCoordinator.usefulContentScript())
          const deadline = timer;
          frame();
          hide(true);
          if (observing || frame || !deadline) return 'still active';
          hide(false);
          if (!observing || timer !== deadline) return 'deadline changed';
          frame();
          if (states.length) return 'stale candidate';
          frame();
          hide(true);
          hide(false);
          if (observing || timer) return 'restarted';
          return states.join(',');
        })()
        """
        let webView = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let result = try await webView.evaluateJavaScript(probe)
        XCTAssertEqual(result as? String, "ready")
    }

    func testUsefulContentScriptTimesOutAndStopsWhenNoRootAppears() async throws {
        let recorder = UsefulContentMessageRecorder()
        let configuration = WKWebViewConfiguration()
        configuration.userContentController.addUserScript(
            WKUserScript(
                source: NotionWebScriptMessageCoordinator.usefulContentScript(
                    timeoutMilliseconds: 50
                ),
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            )
        )
        configuration.userContentController.add(
            recorder,
            contentWorld: .page,
            name: NotionUsefulContentBridge.handlerName
        )
        let webView = WKWebView(
            frame: .init(x: 0, y: 0, width: 400, height: 300),
            configuration: configuration
        )
        webView.loadHTMLString(
            "<!doctype html><html><body><p>Login</p></body></html>",
            baseURL: try XCTUnwrap(URL(string: "https://www.notion.so/login"))
        )

        try await waitUntil { recorder.states == [.timedOut] }
        _ = try await webView.evaluateJavaScript(
            "document.body.append(document.createElement('div'))"
        )
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertEqual(recorder.states, [.timedOut])
        configuration.userContentController.removeScriptMessageHandler(
            forName: NotionUsefulContentBridge.handlerName,
            contentWorld: .page
        )
    }

    func testBridgesLiveInAnIsolatedWorldThatPageScriptsCannotReach() async throws {
        let coordinator = NotionWebScriptMessageCoordinator()
        let configuration = WKWebViewConfiguration()
        coordinator.install(in: configuration.userContentController)
        defer { coordinator.remove(from: configuration.userContentController) }
        let webView = WKWebView(
            frame: .init(x: 0, y: 0, width: 400, height: 300),
            configuration: configuration
        )
        webView.loadHTMLString(
            "<!doctype html><html><body><p>Page</p></body></html>",
            baseURL: try XCTUnwrap(URL(string: "https://www.notion.so/page"))
        )
        let probe = """
            return [
              typeof window.webkit?.messageHandlers?.perchChromeActivity,
              typeof window.webkit?.messageHandlers?.perchScroll,
              typeof window.webkit?.messageHandlers?.perchUsefulContent,
              typeof window.__perchUsefulContentDocumentID,
            ].join(',');
            """

        try await waitUntil {
            let value = try? await webView.callAsyncJavaScript(
                probe,
                arguments: [:],
                in: nil,
                contentWorld: NotionBridgeContentWorld.world
            ) as? String
            return value == "object,object,object,string"
        }
        let pageValue = try await webView.callAsyncJavaScript(
            probe,
            arguments: [:],
            in: nil,
            contentWorld: .page
        ) as? String

        XCTAssertEqual(pageValue, "undefined,undefined,undefined,undefined")
    }

    func testNotionScriptsDoNothingOnCustomURLHosts() async throws {
        let coordinator = NotionWebScriptMessageCoordinator()
        let configuration = WKWebViewConfiguration()
        coordinator.install(in: configuration.userContentController)
        defer { coordinator.remove(from: configuration.userContentController) }
        let webView = WKWebView(
            frame: .init(x: 0, y: 0, width: 400, height: 300),
            configuration: configuration
        )
        webView.loadHTMLString(
            "<!doctype html><html><body><p>Course</p></body></html>",
            baseURL: try XCTUnwrap(URL(string: "https://canvas.example.edu/courses/12"))
        )
        let probe = """
            return [
              typeof window.__perchChromeActivityInstalled,
              typeof window.__perchScrollInstalled,
              typeof window.__perchUsefulContentInstalled,
              document.readyState,
            ].join(',');
            """

        try await waitUntil {
            let value = try? await webView.callAsyncJavaScript(
                probe,
                arguments: [:],
                in: nil,
                contentWorld: NotionBridgeContentWorld.world
            ) as? String
            return value?.hasSuffix(",complete") == true
        }
        let value = try await webView.callAsyncJavaScript(
            probe,
            arguments: [:],
            in: nil,
            contentWorld: NotionBridgeContentWorld.world
        ) as? String

        XCTAssertEqual(value, "undefined,undefined,undefined,complete")
    }

    func testHostGuardListsEveryTrustedNotionHost() {
        let guarded = NotionWebScriptMessageCoordinator.notionHostsOnly("run();")

        for host in NotionScriptMessageOrigin.trustedHosts {
            XCTAssertTrue(guarded.contains("'\(host)'"))
        }
        XCTAssertTrue(guarded.contains("window.location.protocol === 'https:'"))
        XCTAssertTrue(guarded.contains("run();"))
    }

    func testRemovingBridgesClearsTheIsolatedWorldSoTheyCanBeReinstalled() {
        let coordinator = NotionWebScriptMessageCoordinator()
        let controller = WKUserContentController()

        coordinator.install(in: controller)
        coordinator.remove(from: controller)
        coordinator.install(in: controller)

        XCTAssertEqual(controller.userScripts.count, 3)
        coordinator.remove(from: controller)
        XCTAssertTrue(controller.userScripts.isEmpty)
    }

    private func waitUntil(
        timeout: Duration = .seconds(3),
        _ condition: @escaping @MainActor () async -> Bool
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            if await condition() {
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw UsefulContentMessageTestError.timeout
    }
}

@MainActor
private final class UsefulContentMessageRecorder: NSObject, WKScriptMessageHandler {
    private(set) var states: [NotionUsefulContentState] = []

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard let values = message.body as? [String: Any],
              let rawState = values["state"] as? String,
              let state = NotionUsefulContentState(rawValue: rawState),
              let rawDocumentID = values["documentID"] as? String,
              UUID(uuidString: rawDocumentID) != nil
        else {
            return
        }
        states.append(state)
    }
}

private enum UsefulContentMessageTestError: Error {
    case timeout
}
