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
        XCTAssertEqual(firstController.userScripts.count, 4)
        XCTAssertTrue(
            firstController.userScripts.allSatisfy {
                $0.injectionTime == .atDocumentStart && $0.isForMainFrameOnly
            }
        )
        XCTAssertTrue(firstController.userScripts[0].source.contains("beforeinput"))
        XCTAssertTrue(firstController.userScripts[1].source.contains("pagehide"))
        XCTAssertTrue(firstController.userScripts[2].source.contains("MutationObserver"))
        XCTAssertTrue(firstController.userScripts[3].source.contains("perchConnectivity"))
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
        XCTAssertEqual(secondController.userScripts.count, 4)
    }

    func testConnectivityBridgeAcceptsOnlyTrustedMainFrameStates() {
        XCTAssertEqual(
            NotionConnectivityBridge.state(
                from: "offline",
                isMainFrame: true,
                scheme: "https",
                host: "www.notion.so"
            ),
            .offline
        )
        XCTAssertEqual(
            NotionConnectivityBridge.state(
                from: "online",
                isMainFrame: true,
                scheme: "HTTPS",
                host: "app.notion.com"
            ),
            .online
        )
        XCTAssertNil(
            NotionConnectivityBridge.state(
                from: "offline",
                isMainFrame: false,
                scheme: "https",
                host: "www.notion.so"
            )
        )
        XCTAssertNil(
            NotionConnectivityBridge.state(
                from: "offline",
                isMainFrame: true,
                scheme: "http",
                host: "www.notion.so"
            )
        )
        XCTAssertNil(
            NotionConnectivityBridge.state(
                from: "offline",
                isMainFrame: true,
                scheme: "https",
                host: "example.com"
            )
        )
        XCTAssertNil(
            NotionConnectivityBridge.state(
                from: "unknown",
                isMainFrame: true,
                scheme: "https",
                host: "www.notion.so"
            )
        )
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

        XCTAssertEqual(controller.userScripts.count, 4)
        coordinator.remove(from: controller)
        XCTAssertTrue(controller.userScripts.isEmpty)
    }

    func testSPANavigationBridgeValidatesTrustedMessagesWorkspaceCompatibilityAndPaths() throws {
        let requestID = UUID()
        let pageID = "0123456789abcdef0123456789abcdef"
        let validBody: [String: Any] = [
            "requestID": requestID.uuidString,
            "targetPageID": pageID.uppercased(),
            "state": "ready",
        ]

        XCTAssertEqual(
            NotionSPANavigationBridge.message(
                from: validBody,
                isMainFrame: true,
                scheme: "https",
                host: "www.notion.so"
            ),
            NotionSPANavigationMessage(
                requestID: requestID,
                targetPageID: pageID,
                state: .ready
            )
        )
        XCTAssertNil(
            NotionSPANavigationBridge.message(
                from: validBody,
                isMainFrame: false,
                scheme: "https",
                host: "www.notion.so"
            )
        )
        XCTAssertNil(
            NotionSPANavigationBridge.message(
                from: validBody,
                isMainFrame: true,
                scheme: "https",
                host: "evil.example"
            )
        )

        let sameWorkspaceA = try XCTUnwrap(URL(string: "https://www.notion.so/acme/First-0123456789abcdef0123456789abcdef"))
        let sameWorkspaceB = try XCTUnwrap(URL(string: "https://www.notion.com/acme/Second-fedcba9876543210fedcba9876543210"))
        let otherWorkspaceB = try XCTUnwrap(URL(string: "https://www.notion.so/other/Second-fedcba9876543210fedcba9876543210"))
        let appHostB = try XCTUnwrap(URL(string: "https://app.notion.com/acme/Second-fedcba9876543210fedcba9876543210"))

        XCTAssertTrue(NotionSPANavigationBridge.canRouteInPlace(from: sameWorkspaceA, to: sameWorkspaceB))
        XCTAssertFalse(NotionSPANavigationBridge.canRouteInPlace(from: sameWorkspaceA, to: sameWorkspaceA))
        XCTAssertFalse(NotionSPANavigationBridge.canRouteInPlace(from: sameWorkspaceA, to: otherWorkspaceB))
        XCTAssertFalse(NotionSPANavigationBridge.canRouteInPlace(from: sameWorkspaceA, to: appHostB))
        XCTAssertEqual(
            NotionSPANavigationBridge.hyphenatedPageID(pageID),
            "01234567-89ab-cdef-0123-456789abcdef"
        )
        XCTAssertEqual(
            NotionSPANavigationBridge.targetRelativePath(
                for: try XCTUnwrap(URL(string: "https://www.notion.com/acme/Second-fedcba9876543210fedcba9876543210?pvs=4")),
                pageID: "fedcba9876543210fedcba9876543210"
            ),
            "/acme/Second-fedcba9876543210fedcba9876543210?pvs=4"
        )
        XCTAssertTrue(
            NotionWebScriptMessageCoordinator.handlerNames.contains(
                NotionSPANavigationBridge.handlerName
            )
        )
    }

    func testSPANavigationScriptsDispatchInPageTransitionAndPostReadyToIsolatedWorld() async throws {
        let coordinator = NotionWebScriptMessageCoordinator()
        let delegate = SPANavigationDelegateRecorder()
        coordinator.delegate = delegate
        let configuration = WKWebViewConfiguration()
        let generation = coordinator.install(in: configuration.userContentController)
        defer { coordinator.remove(from: configuration.userContentController) }

        let targetPageID = "fedcba9876543210fedcba9876543210"
        let targetHyphenated = try XCTUnwrap(
            NotionSPANavigationBridge.hyphenatedPageID(targetPageID)
        )
        let webView = WKWebView(
            frame: .init(x: 0, y: 0, width: 420, height: 320),
            configuration: configuration
        )
        let html = """
        <!doctype html>
        <html>
        <body>
          <div id="notion-app">
            <div class="notion-frame">
              <div class="notion-page-content" style="width: 300px; height: 200px;">
                <a id="target-link" href="/Second-\(targetPageID)">Second</a>
              </div>
            </div>
          </div>
          <script>
            document.getElementById('target-link').addEventListener('click', (event) => {
              event.preventDefault();
              window.history.pushState(null, '', '/Second-\(targetPageID)');
              const next = document.createElement('div');
              next.className = 'notion-page-content';
              next.setAttribute('data-block-id', '\(targetHyphenated)');
              next.style.width = '300px';
              next.style.height = '200px';
              next.textContent = 'Loaded';
              document.querySelector('.notion-frame').replaceChildren(next);
            });
          </script>
        </body>
        </html>
        """
        webView.loadHTMLString(
            html,
            baseURL: try XCTUnwrap(
                URL(string: "https://www.notion.so/First-0123456789abcdef0123456789abcdef")
            )
        )
        try await waitUntil {
            let ready = try? await webView.evaluateJavaScript(
                "document.readyState === 'complete' && Boolean(document.getElementById('target-link'))"
            ) as? Bool
            return ready == true
        }

        let requestID = UUID()
        let request = NotionSPANavigationRequest(
            requestID: requestID,
            targetPageID: targetPageID,
            targetURL: try XCTUnwrap(URL(string: "https://www.notion.so/Second-\(targetPageID)")),
            targetRelativePath: "/Second-\(targetPageID)",
            targetHyphenatedID: targetHyphenated
        )
        var dispatchedResult: Bool?
        NotionWebSession.performSPANavigation(in: webView, request: request) { dispatched in
            dispatchedResult = dispatched
        }

        try await waitUntil { dispatchedResult != nil && !delegate.messages.isEmpty }
        XCTAssertEqual(dispatchedResult, true)
        XCTAssertEqual(
            delegate.messages,
            [
                NotionSPANavigationMessage(
                    requestID: requestID,
                    targetPageID: targetPageID,
                    state: .ready
                ),
            ]
        )
        XCTAssertEqual(delegate.generations, [generation])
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

@MainActor
private final class SPANavigationDelegateRecorder: NotionWebScriptMessageHandling {
    private(set) var messages: [NotionSPANavigationMessage] = []
    private(set) var generations: [UInt] = []

    func handleEditorActivity(
        _: NotionEditorActivity,
        from _: WKWebView?,
        generation _: UInt
    ) {}

    func handleScrollSnapshot(
        _: NotionScrollSnapshot,
        from _: WKWebView?,
        generation _: UInt
    ) {}

    func handleUsefulContent(
        _: NotionUsefulContentMessage,
        from _: WKWebView?,
        generation _: UInt
    ) {}

    func handleSPANavigation(
        _ message: NotionSPANavigationMessage,
        from _: WKWebView?,
        generation: UInt
    ) {
        messages.append(message)
        generations.append(generation)
    }
}
