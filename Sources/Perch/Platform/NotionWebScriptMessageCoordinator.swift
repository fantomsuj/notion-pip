import Foundation
import WebKit

typealias NotionWebActivityBridgeRemover = @MainActor (WKUserContentController) -> Void

/// The isolated JavaScript world Perch's bridge scripts and message handlers
/// live in. Page scripts share the DOM but can't see these handlers, so they
/// can't fake typing, scroll or content-ready messages.
enum NotionBridgeContentWorld {
    @MainActor
    static let world = WKContentWorld.world(name: "com.fantomsuj.Perch.notion-bridge")
}

enum NotionEditorActivity: String, Equatable {
    case typingStarted
    case editingEnded
}

enum NotionScriptMessageOrigin {
    static let trustedHosts: Set<String> = [
        "app.notion.com",
        "notion.com",
        "www.notion.com",
        "notion.so",
        "www.notion.so",
    ]

    static func isTrusted(isMainFrame: Bool, scheme: String, host: String) -> Bool {
        isMainFrame
            && scheme.lowercased() == "https"
            && trustedHosts.contains(host.lowercased())
    }
}

enum NotionPageConnectivityState: String, Equatable, Sendable {
    case online
    case offline
}

enum NotionConnectivityBridge {
    static let handlerName = "perchConnectivity"

    static func state(
        from body: Any,
        isMainFrame: Bool,
        scheme: String,
        host: String
    ) -> NotionPageConnectivityState? {
        guard NotionScriptMessageOrigin.isTrusted(
            isMainFrame: isMainFrame,
            scheme: scheme,
            host: host
        ),
              let raw = body as? String
        else {
            return nil
        }
        return NotionPageConnectivityState(rawValue: raw)
    }
}

enum NotionEditorActivityBridge {
    static let handlerName = "perchChromeActivity"

    static func activity(
        from body: Any,
        isMainFrame: Bool,
        scheme: String,
        host: String
    ) -> NotionEditorActivity? {
        guard NotionScriptMessageOrigin.isTrusted(
            isMainFrame: isMainFrame,
            scheme: scheme,
            host: host
        ),
              let rawActivity = body as? String
        else {
            return nil
        }

        return NotionEditorActivity(rawValue: rawActivity)
    }
}

struct NotionScrollSnapshot: Equatable, Sendable {
    let x: Double
    let y: Double
    let progress: Double
}

enum NotionScrollBridge {
    static let handlerName = "perchScroll"

    /// JavaScript that defines `perchNotionScroller()` and `perchScrollSnapshot()`.
    ///
    /// Notion scrolls a page inside `.notion-frame .notion-scroller`, not the window, so
    /// `window.scrollY` stays 0. The first match in document order is the page scroller,
    /// because the horizontal scrollers inside tables and boards are its descendants. Pages
    /// that don't use Notion's layout fall back to the document's own scrolling element.
    static let scrollerHelpers = #"""
        const perchNotionScroller = () =>
          document.querySelector('.notion-frame .notion-scroller')
            || document.scrollingElement
            || document.documentElement;
        const perchScrollSnapshot = () => {
          const scroller = perchNotionScroller();
          const y = scroller.scrollTop;
          const maximum = Math.max(0, scroller.scrollHeight - scroller.clientHeight);
          return {
            x: scroller.scrollLeft,
            y,
            progress: maximum > 0 ? Math.min(1, Math.max(0, y / maximum)) : 0,
          };
        };
        """#

    static func snapshot(
        from body: Any,
        isMainFrame: Bool,
        scheme: String,
        host: String
    ) -> NotionScrollSnapshot? {
        guard NotionScriptMessageOrigin.isTrusted(
            isMainFrame: isMainFrame,
            scheme: scheme,
            host: host
        ),
              let values = body as? [String: Any],
              Set(values.keys) == ["x", "y", "progress"],
              let x = (values["x"] as? NSNumber)?.doubleValue,
              let y = (values["y"] as? NSNumber)?.doubleValue,
              let progress = (values["progress"] as? NSNumber)?.doubleValue,
              x.isFinite,
              y.isFinite,
              progress.isFinite,
              (0 ... 1).contains(progress)
        else {
            return nil
        }
        return NotionScrollSnapshot(x: x, y: y, progress: progress)
    }
}

enum NotionUsefulContentState: String, Equatable, Sendable {
    case ready
    case timedOut
}

struct NotionUsefulContentMessage: Equatable, Sendable {
    let state: NotionUsefulContentState
    let documentID: UUID
}

enum NotionUsefulContentBridge {
    static let handlerName = "perchUsefulContent"
    static let documentIdentifierExpression =
        "window.__perchUsefulContentDocumentID ?? null"

    static func message(
        from body: Any,
        isMainFrame: Bool,
        scheme: String,
        host: String
    ) -> NotionUsefulContentMessage? {
        guard NotionScriptMessageOrigin.isTrusted(
            isMainFrame: isMainFrame,
            scheme: scheme,
            host: host
        ), let values = body as? [String: Any],
           Set(values.keys) == ["state", "documentID"],
           let rawState = values["state"] as? String,
           let state = NotionUsefulContentState(rawValue: rawState),
           let rawDocumentID = values["documentID"] as? String,
           let documentID = UUID(uuidString: rawDocumentID)
        else {
            return nil
        }
        return NotionUsefulContentMessage(state: state, documentID: documentID)
    }
}

enum NotionSPANavigationState: String, Equatable, Sendable {
    case ready
    case fallback
}

struct NotionSPANavigationMessage: Equatable, Sendable {
    let requestID: UUID
    let targetPageID: String
    let state: NotionSPANavigationState
}

enum NotionSPANavigationBridge {
    static let handlerName = "perchSPANavigation"

    static func message(
        from body: Any,
        isMainFrame: Bool,
        scheme: String,
        host: String
    ) -> NotionSPANavigationMessage? {
        guard NotionScriptMessageOrigin.isTrusted(
            isMainFrame: isMainFrame,
            scheme: scheme,
            host: host
        ), let values = body as? [String: Any],
           Set(values.keys) == ["requestID", "targetPageID", "state"],
           let rawRequestID = values["requestID"] as? String,
           let requestID = UUID(uuidString: rawRequestID),
           let rawTargetPageID = values["targetPageID"] as? String,
           rawTargetPageID.count == 32,
           rawTargetPageID.allSatisfy({ $0.isASCII && $0.isHexDigit }),
           let rawState = values["state"] as? String,
           let state = NotionSPANavigationState(rawValue: rawState)
        else {
            return nil
        }
        return NotionSPANavigationMessage(
            requestID: requestID,
            targetPageID: rawTargetPageID.lowercased(),
            state: state
        )
    }

    /// Returns `true` when `currentURL` is already on a live Notion page in a
    /// compatible host family and workspace for in-page SPA routing to `targetURL`.
    static func canRouteInPlace(from currentURL: URL?, to targetURL: URL) -> Bool {
        guard let currentURL,
              let currentHost = currentURL.host?.lowercased(),
              let targetHost = targetURL.host?.lowercased(),
              NotionScriptMessageOrigin.isTrusted(
                  isMainFrame: true,
                  scheme: currentURL.scheme ?? "",
                  host: currentHost
              ),
              NotionScriptMessageOrigin.isTrusted(
                  isMainFrame: true,
                  scheme: targetURL.scheme ?? "",
                  host: targetHost
              ),
              let currentPage = try? NotionPageReference(validating: currentURL),
              let targetPage = try? NotionPageReference(validating: targetURL),
              currentPage.pageID != targetPage.pageID
        else {
            return false
        }

        let currentIsAppHost = currentHost == "app.notion.com"
        let targetIsAppHost = targetHost == "app.notion.com"
        guard currentIsAppHost == targetIsAppHost else {
            return false
        }

        if let currentWorkspace = workspaceSlug(from: currentURL),
           let targetWorkspace = workspaceSlug(from: targetURL),
           currentWorkspace != targetWorkspace
        {
            return false
        }
        return true
    }

    static func workspaceSlug(from url: URL) -> String? {
        let components = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }
        guard components.count >= 2 else { return nil }
        return components[0].lowercased()
    }

    static func hyphenatedPageID(_ pageID: String) -> String? {
        let normalized = pageID.lowercased()
        guard normalized.count == 32,
              normalized.allSatisfy({ $0.isASCII && $0.isHexDigit })
        else {
            return nil
        }
        let i8 = normalized.index(normalized.startIndex, offsetBy: 8)
        let i12 = normalized.index(i8, offsetBy: 4)
        let i16 = normalized.index(i12, offsetBy: 4)
        let i20 = normalized.index(i16, offsetBy: 4)
        return "\(normalized[..<i8])-\(normalized[i8..<i12])-\(normalized[i12..<i16])-\(normalized[i16..<i20])-\(normalized[i20...])"
    }

    static func targetRelativePath(for targetURL: URL, pageID: String) -> String {
        guard let components = URLComponents(url: targetURL, resolvingAgainstBaseURL: false) else {
            return "/\(pageID)"
        }
        var path = components.percentEncodedPath
        if path.isEmpty || !path.hasPrefix("/") {
            path = "/\(pageID)"
        }
        if let query = components.percentEncodedQuery, !query.isEmpty {
            path += "?\(query)"
        }
        return path
    }

    /// Runs in `NotionBridgeContentWorld.world` right before dispatching the SPA
    /// transition. Captures the outgoing page root and watches for the target
    /// Notion page block or a fresh visible page root before reporting ready.
    static let startWatcherScript = #"""
        return (() => {
          if (typeof window.__perchCancelSPANavigation === 'function') {
            window.__perchCancelSPANavigation();
          }

          const visibleContentRoot = () => {
            const roots = document.querySelectorAll(
              '.notion-page-content, [data-content-editable-root="true"]'
            );
            for (const root of roots) {
              const rect = root.getBoundingClientRect();
              const style = window.getComputedStyle(root);
              if (root.isConnected && rect.width > 0 && rect.height > 0 &&
                  style.display !== 'none' && style.visibility !== 'hidden') {
                return root;
              }
            }
            return null;
          };

          const hasVisibleTargetBlock = () => {
            if (!targetHyphenatedID) return false;
            const selector = '[data-block-id="' + targetHyphenatedID + '"]';
            const elements = document.querySelectorAll(selector);
            for (const element of elements) {
              const rect = element.getBoundingClientRect();
              const style = window.getComputedStyle(element);
              if (element.isConnected && rect.width > 0 && rect.height > 0 &&
                  style.display !== 'none' && style.visibility !== 'hidden') {
                return true;
              }
            }
            return false;
          };

          const matchesTargetLocation = () => {
            const normalizedPath = (window.location.pathname || '')
              .toLowerCase()
              .replace(/-/g, '');
            return normalizedPath.includes(targetPageID);
          };

          const outgoingRoot = visibleContentRoot();
          let observer = null;
          let inspectTimer = null;
          let timeout = null;
          let stopped = false;

          const stop = () => {
            if (stopped) return;
            stopped = true;
            observer?.disconnect();
            observer = null;
            if (inspectTimer !== null) window.clearTimeout(inspectTimer);
            inspectTimer = null;
            if (timeout !== null) window.clearTimeout(timeout);
            timeout = null;
            window.removeEventListener('pagehide', stop, true);
            if (window.__perchCancelSPANavigation === stop) {
              delete window.__perchCancelSPANavigation;
            }
          };

          const finish = (state) => {
            if (stopped) return;
            stop();
            window.webkit?.messageHandlers?.perchSPANavigation?.postMessage({
              requestID,
              targetPageID,
              state,
            });
          };

          const inspect = () => {
            inspectTimer = null;
            if (stopped) return;
            if (!matchesTargetLocation()) return;
            if (hasVisibleTargetBlock()) {
              finish('ready');
              return;
            }
            const currentRoot = visibleContentRoot();
            if (currentRoot && outgoingRoot !== null && currentRoot !== outgoingRoot) {
              finish('ready');
            }
          };

          const schedule = () => {
            if (!stopped && inspectTimer === null) {
              inspectTimer = window.setTimeout(inspect, 0);
            }
          };

          window.__perchCancelSPANavigation = stop;
          window.addEventListener('pagehide', stop, { capture: true, once: true });
          if (document.documentElement) {
            observer = new MutationObserver(schedule);
            observer.observe(document.documentElement, {
              attributes: true,
              attributeFilter: ['class', 'data-block-id', 'hidden', 'style'],
              childList: true,
              subtree: true,
            });
          }
          timeout = window.setTimeout(() => stop(), timeoutMilliseconds);
          schedule();
          return true;
        })();
        """#

    /// Runs in `.page` content world so Notion's React click handler or
    /// `popstate` router transitions the page in-place without tearing down the
    /// JS heap, WebSocket, or IndexedDB connections.
    static let dispatchScript = #"""
        return (() => {
          const trustedHosts = new Set([
            'app.notion.com',
            'notion.com',
            'www.notion.com',
            'notion.so',
            'www.notion.so',
          ]);
          if (window.location.protocol !== 'https:' ||
              !trustedHosts.has(window.location.hostname.toLowerCase())) {
            return false;
          }
          const appRoot = document.querySelector('#notion-app, .notion-app-inner, .notion-frame');
          if (!appRoot) {
            return false;
          }

          const anchors = document.querySelectorAll('a[href]');
          for (const anchor of anchors) {
            if (anchor.target && anchor.target !== '_self') continue;
            try {
              const url = new URL(anchor.getAttribute('href'), window.location.origin);
              if (url.protocol !== 'https:' ||
                  !trustedHosts.has(url.hostname.toLowerCase())) {
                continue;
              }
              const normalizedPath = url.pathname.toLowerCase().replace(/-/g, '');
              if (normalizedPath.includes(targetPageID)) {
                anchor.click();
                return true;
              }
            } catch (_) {
              continue;
            }
          }

          window.history.pushState(null, '', targetPath);
          window.dispatchEvent(new PopStateEvent('popstate', { state: null }));
          return true;
        })();
        """#
}

#if PERCH_DEVELOPER
/// Measures, in developer builds, how long each key takes inside the Notion page:
/// from the key event's timestamp to the first frame after Notion handled it.
enum NotionKeyDelayBridge {
    static let handlerName = "perchKeyDelay"

    static func milliseconds(
        from body: Any,
        isMainFrame: Bool,
        scheme: String,
        host: String
    ) -> Double? {
        guard NotionScriptMessageOrigin.isTrusted(
            isMainFrame: isMainFrame,
            scheme: scheme,
            host: host
        ),
              let value = (body as? NSNumber)?.doubleValue,
              value.isFinite,
              (0 ... 60_000).contains(value)
        else {
            return nil
        }
        return value
    }

    /// Runs `setTimeout` from inside `requestAnimationFrame`, so the reading is
    /// taken just after the frame that shows the key has been produced.
    static let script = #"""
        (() => {
          if (window.__perchKeyDelayInstalled) return;
          window.__perchKeyDelayInstalled = true;
          document.addEventListener('keydown', (event) => {
            if (event.repeat) return;
            const start = event.timeStamp;
            window.requestAnimationFrame(() => {
              window.setTimeout(() => {
                window.webkit?.messageHandlers?.perchKeyDelay?.postMessage(
                  performance.now() - start
                );
              }, 0);
            });
          }, true);
        })();
        """#
}

@MainActor
private final class NotionKeyDelayMessageHandler: NSObject, WKScriptMessageHandler {
    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard let milliseconds = NotionKeyDelayBridge.milliseconds(
            from: message.body,
            isMainFrame: message.frameInfo.isMainFrame,
            scheme: message.frameInfo.securityOrigin.protocol,
            host: message.frameInfo.securityOrigin.host
        ) else {
            return
        }
        DeveloperDiagnosticsLog.shared.recordKeyDelay(
            .milliseconds(milliseconds),
            stage: .page
        )
    }
}
#endif

@MainActor
protocol NotionWebScriptMessageHandling: AnyObject {
    func handleEditorActivity(
        _ activity: NotionEditorActivity,
        from webView: WKWebView?,
        generation: UInt
    )

    func handleScrollSnapshot(
        _ snapshot: NotionScrollSnapshot,
        from webView: WKWebView?,
        generation: UInt
    )

    func handleUsefulContent(
        _ message: NotionUsefulContentMessage,
        from webView: WKWebView?,
        generation: UInt
    )

    func handleSPANavigation(
        _ message: NotionSPANavigationMessage,
        from webView: WKWebView?,
        generation: UInt
    )

    func handlePageConnectivity(
        _ state: NotionPageConnectivityState,
        from webView: WKWebView?,
        generation: UInt
    )
}

extension NotionWebScriptMessageHandling {
    func handleSPANavigation(
        _: NotionSPANavigationMessage,
        from _: WKWebView?,
        generation _: UInt
    ) {}

    func handlePageConnectivity(
        _: NotionPageConnectivityState,
        from _: WKWebView?,
        generation _: UInt
    ) {}
}

@MainActor
private final class WeakNotionEditorActivityMessageHandler: NSObject, WKScriptMessageHandler {
    weak var delegate: (any NotionWebScriptMessageHandling)?
    let generation: UInt

    init(generation: UInt) {
        self.generation = generation
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard let activity = NotionEditorActivityBridge.activity(
            from: message.body,
            isMainFrame: message.frameInfo.isMainFrame,
            scheme: message.frameInfo.securityOrigin.protocol,
            host: message.frameInfo.securityOrigin.host
        ) else {
            return
        }

        delegate?.handleEditorActivity(
            activity,
            from: message.webView,
            generation: generation
        )
    }
}

@MainActor
private final class WeakNotionScrollMessageHandler: NSObject, WKScriptMessageHandler {
    weak var delegate: (any NotionWebScriptMessageHandling)?
    let generation: UInt

    init(generation: UInt) {
        self.generation = generation
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard let snapshot = NotionScrollBridge.snapshot(
            from: message.body,
            isMainFrame: message.frameInfo.isMainFrame,
            scheme: message.frameInfo.securityOrigin.protocol,
            host: message.frameInfo.securityOrigin.host
        ) else {
            return
        }
        delegate?.handleScrollSnapshot(
            snapshot,
            from: message.webView,
            generation: generation
        )
    }
}

@MainActor
private final class WeakNotionUsefulContentMessageHandler: NSObject, WKScriptMessageHandler {
    weak var delegate: (any NotionWebScriptMessageHandling)?
    let generation: UInt

    init(generation: UInt) {
        self.generation = generation
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard let usefulContentMessage = NotionUsefulContentBridge.message(
            from: message.body,
            isMainFrame: message.frameInfo.isMainFrame,
            scheme: message.frameInfo.securityOrigin.protocol,
            host: message.frameInfo.securityOrigin.host
        ) else { return }
        delegate?.handleUsefulContent(
            usefulContentMessage,
            from: message.webView,
            generation: generation
        )
    }
}

@MainActor
private final class WeakNotionSPANavigationMessageHandler: NSObject, WKScriptMessageHandler {
    weak var delegate: (any NotionWebScriptMessageHandling)?
    let generation: UInt

    init(generation: UInt) {
        self.generation = generation
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard let spaMessage = NotionSPANavigationBridge.message(
            from: message.body,
            isMainFrame: message.frameInfo.isMainFrame,
            scheme: message.frameInfo.securityOrigin.protocol,
            host: message.frameInfo.securityOrigin.host
        ) else { return }
        delegate?.handleSPANavigation(
            spaMessage,
            from: message.webView,
            generation: generation
        )
    }
}

@MainActor
private final class WeakNotionConnectivityMessageHandler: NSObject, WKScriptMessageHandler {
    weak var delegate: (any NotionWebScriptMessageHandling)?
    let generation: UInt

    init(generation: UInt) {
        self.generation = generation
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard let connectivityState = NotionConnectivityBridge.state(
            from: message.body,
            isMainFrame: message.frameInfo.isMainFrame,
            scheme: message.frameInfo.securityOrigin.protocol,
            host: message.frameInfo.securityOrigin.host
        ) else { return }
        delegate?.handlePageConnectivity(
            connectivityState,
            from: message.webView,
            generation: generation
        )
    }
}

@MainActor
final class NotionWebScriptMessageCoordinator {
    weak var delegate: (any NotionWebScriptMessageHandling)?
    private(set) var generation: UInt = 0

    private let removeBridges: NotionWebActivityBridgeRemover
    private let nextGeneration: (@MainActor () -> UInt)?
    private var activityHandler: WeakNotionEditorActivityMessageHandler?
    private var scrollHandler: WeakNotionScrollMessageHandler?
    private var usefulContentHandler: WeakNotionUsefulContentMessageHandler?
    private var spaNavigationHandler: WeakNotionSPANavigationMessageHandler?
    private var connectivityHandler: WeakNotionConnectivityMessageHandler?

    init(
        removeBridges: @escaping NotionWebActivityBridgeRemover =
            NotionWebScriptMessageCoordinator.removeAllBridges(from:),
        nextGeneration: (@MainActor () -> UInt)? = nil
    ) {
        self.removeBridges = removeBridges
        self.nextGeneration = nextGeneration
    }

    /// Removes every bridge handler and user script Perch installs.
    static func removeAllBridges(from controller: WKUserContentController) {
        for name in Self.handlerNames {
            controller.removeScriptMessageHandler(
                forName: name,
                contentWorld: NotionBridgeContentWorld.world
            )
        }
        controller.removeAllUserScripts()
    }

    static var handlerNames: [String] {
        var names = [
            NotionEditorActivityBridge.handlerName,
            NotionScrollBridge.handlerName,
            NotionUsefulContentBridge.handlerName,
            NotionSPANavigationBridge.handlerName,
            NotionConnectivityBridge.handlerName,
        ]
        #if PERCH_DEVELOPER
        names.append(NotionKeyDelayBridge.handlerName)
        #endif
        return names
    }

    /// The editor script plus, in developer builds, the key delay probe. The probe
    /// rides along in the same user script so release and developer builds install
    /// the same scripts.
    static var editorScript: String {
        #if PERCH_DEVELOPER
        return editorActivityScript + "\n" + NotionKeyDelayBridge.script
        #else
        return editorActivityScript
        #endif
    }

    @discardableResult
    func install(in controller: WKUserContentController) -> UInt {
        generation = nextGeneration?() ?? (generation &+ 1)
        let activityHandler = WeakNotionEditorActivityMessageHandler(
            generation: generation
        )
        activityHandler.delegate = delegate
        let scrollHandler = WeakNotionScrollMessageHandler(generation: generation)
        scrollHandler.delegate = delegate
        let usefulContentHandler = WeakNotionUsefulContentMessageHandler(generation: generation)
        usefulContentHandler.delegate = delegate
        let spaNavigationHandler = WeakNotionSPANavigationMessageHandler(generation: generation)
        spaNavigationHandler.delegate = delegate
        let connectivityHandler = WeakNotionConnectivityMessageHandler(generation: generation)
        connectivityHandler.delegate = delegate
        self.activityHandler = activityHandler
        self.scrollHandler = scrollHandler
        self.usefulContentHandler = usefulContentHandler
        self.spaNavigationHandler = spaNavigationHandler
        self.connectivityHandler = connectivityHandler

        controller.addUserScript(
            WKUserScript(
                source: Self.notionHostsOnly(Self.editorScript),
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true,
                in: NotionBridgeContentWorld.world
            )
        )
        controller.add(
            activityHandler,
            contentWorld: NotionBridgeContentWorld.world,
            name: NotionEditorActivityBridge.handlerName
        )
        #if PERCH_DEVELOPER
        controller.add(
            NotionKeyDelayMessageHandler(),
            contentWorld: NotionBridgeContentWorld.world,
            name: NotionKeyDelayBridge.handlerName
        )
        #endif
        controller.addUserScript(
            WKUserScript(
                source: Self.notionHostsOnly(Self.scrollScript),
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true,
                in: NotionBridgeContentWorld.world
            )
        )
        controller.add(
            scrollHandler,
            contentWorld: NotionBridgeContentWorld.world,
            name: NotionScrollBridge.handlerName
        )
        controller.addUserScript(
            WKUserScript(
                source: Self.notionHostsOnly(Self.usefulContentScript()),
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true,
                in: NotionBridgeContentWorld.world
            )
        )
        controller.add(
            usefulContentHandler,
            contentWorld: NotionBridgeContentWorld.world,
            name: NotionUsefulContentBridge.handlerName
        )
        controller.add(
            spaNavigationHandler,
            contentWorld: NotionBridgeContentWorld.world,
            name: NotionSPANavigationBridge.handlerName
        )
        controller.addUserScript(
            WKUserScript(
                source: Self.notionHostsOnly(Self.connectivityScript),
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true,
                in: NotionBridgeContentWorld.world
            )
        )
        controller.add(
            connectivityHandler,
            contentWorld: NotionBridgeContentWorld.world,
            name: NotionConnectivityBridge.handlerName
        )
        return generation
    }

    /// Wraps a bridge script so it only runs on Notion's own hosts. Custom
    /// pinned URLs share the web view, and the Notion scripts (including a
    /// whole-document MutationObserver) have no work to do on other sites.
    static func notionHostsOnly(_ script: String) -> String {
        let hosts = NotionScriptMessageOrigin.trustedHosts.sorted()
            .map { "'\($0)'" }
            .joined(separator: ", ")
        return """
            if (window.location.protocol === 'https:' &&
                [\(hosts)].includes(window.location.hostname.toLowerCase())) {
            \(script)
            }
            """
    }

    func remove(from controller: WKUserContentController) {
        activityHandler?.delegate = nil
        activityHandler = nil
        scrollHandler?.delegate = nil
        scrollHandler = nil
        usefulContentHandler?.delegate = nil
        usefulContentHandler = nil
        spaNavigationHandler?.delegate = nil
        spaNavigationHandler = nil
        connectivityHandler?.delegate = nil
        connectivityHandler = nil
        removeBridges(controller)
        generation = nextGeneration?() ?? (generation &+ 1)
    }

    private static let connectivityScript = #"""
        (() => {
          if (window.__perchConnectivityInstalled) return;
          window.__perchConnectivityInstalled = true;

          const post = (state) => {
            window.webkit?.messageHandlers?.perchConnectivity?.postMessage(state);
          };

          window.addEventListener('offline', () => post('offline'));
          window.addEventListener('online', () => post('online'));
          if (navigator.onLine === false) {
            post('offline');
          }
        })();
        """#

    private static let editorActivityScript = #"""
        (() => {
          if (window.__perchChromeActivityInstalled) return;
          window.__perchChromeActivityInstalled = true;

          var isTyping = false;
          var lastTypingPostAt = 0;

          const editableElement = (node) => {
            const element = node instanceof Element ? node : node?.parentElement;
            if (!element) return null;

            const textControl = element.closest('input, textarea');
            if (textControl && !textControl.disabled && !textControl.readOnly) {
              return textControl;
            }

            const editable = element.closest('[contenteditable]');
            if (!editable || editable.getAttribute('contenteditable') === 'false') {
              return null;
            }
            return editable;
          };

          const postActivity = (activity) => {
            window.webkit?.messageHandlers?.perchChromeActivity?.postMessage(activity);
          };

          // Perch can clear its typing flag without telling this script, so the
          // message is repeated while typing goes on, but once a second rather than
          // once per keystroke.
          const publishTypingStarted = () => {
            const now = performance.now();
            if (isTyping && now - lastTypingPostAt < 1000) return;
            isTyping = true;
            lastTypingPostAt = now;
            postActivity('typingStarted');
          };

          const publishEditingEnded = () => {
            if (!isTyping) return;
            isTyping = false;
            postActivity('editingEnded');
          };

          document.addEventListener('beforeinput', (event) => {
            if (editableElement(event.target)) publishTypingStarted();
          }, true);

          document.addEventListener('pointermove', publishEditingEnded, {
            capture: true,
            passive: true,
          });

          document.addEventListener('focusout', (event) => {
            if (!editableElement(event.target)) return;
            window.setTimeout(() => {
              if (!editableElement(document.activeElement)) publishEditingEnded();
            }, 0);
          }, true);

          document.addEventListener('keydown', (event) => {
            if (event.key === 'Tab' || event.key === 'Escape') publishEditingEnded();
          }, true);
        })();
        """#

    private static let scrollScript = #"""
        (() => {
          if (window.__perchScrollInstalled) return;
          window.__perchScrollInstalled = true;
          \#(NotionScrollBridge.scrollerHelpers)
          let timer = null;
          let pageTarget = null;

          const publish = () => {
            if (timer !== null) window.clearTimeout(timer);
            timer = null;
            pageTarget = null;
            window.webkit?.messageHandlers?.perchScroll?.postMessage(perchScrollSnapshot());
          };

          // Scroll events from an element don't bubble, so listen in the capture phase.
          // Only the page scroller (or the document itself) counts, not tables or sidebars.
          document.addEventListener('scroll', (event) => {
            // Revalidate on a new target or burst. The snapshot itself always
            // resolves the current scroller because Notion can replace the page.
            if (event.target !== pageTarget) {
              const scroller = perchNotionScroller();
              const isPageScroll = event.target === scroller
                || (event.target === document
                  && (scroller === document.scrollingElement
                    || scroller === document.documentElement));
              if (!isPageScroll) return;
              pageTarget = event.target;
            }
            if (timer !== null) window.clearTimeout(timer);
            timer = window.setTimeout(publish, 120);
          }, { capture: true, passive: true });
          window.addEventListener('pagehide', publish, { capture: true });
        })();
        """#

    static func usefulContentScript(timeoutMilliseconds: Int = 30_000) -> String {
        #"""
        (() => {
          if (window.__perchUsefulContentInstalled) return;
          window.__perchUsefulContentInstalled = true;

          const documentID = window.crypto?.randomUUID?.();
          if (!documentID) return;
          Object.defineProperty(window, '__perchUsefulContentDocumentID', {
            configurable: false,
            enumerable: false,
            value: documentID,
            writable: false,
          });

          let observer = null;
          let frameRequest = null;
          let timeout = null;
          let candidate = null;
          let stopped = false;

          const visibleContentRoot = () => {
            const roots = document.querySelectorAll(
              '.notion-page-content, [data-content-editable-root="true"]'
            );
            for (const root of roots) {
              const rect = root.getBoundingClientRect();
              const style = window.getComputedStyle(root);
              if (root.isConnected && rect.width > 0 && rect.height > 0 &&
                  style.display !== 'none' && style.visibility !== 'hidden') {
                return root;
              }
            }
            return null;
          };

          const pause = () => {
            candidate = null;
            observer?.disconnect();
            observer = null;
            if (frameRequest !== null) window.cancelAnimationFrame(frameRequest);
            frameRequest = null;
          };

          const stop = () => {
            if (stopped) return;
            stopped = true;
            pause();
            document.removeEventListener('visibilitychange', updateVisibility);
            if (timeout !== null) window.clearTimeout(timeout);
            timeout = null;
            window.removeEventListener('pagehide', stop, true);
          };

          const finish = (state) => {
            if (stopped) return;
            stop();
            window.webkit?.messageHandlers?.\#(NotionUsefulContentBridge.handlerName)?.postMessage({
              state,
              documentID,
            });
          };

          const inspect = () => {
            frameRequest = null;
            if (stopped || document.hidden) return;
            const root = visibleContentRoot();
            if (!root) {
              candidate = null;
              return;
            }
            if (root !== candidate) {
              candidate = root;
              frameRequest = window.requestAnimationFrame(inspect);
              return;
            }
            finish('\#(NotionUsefulContentState.ready.rawValue)');
          };

          const schedule = () => {
            if (!stopped && !document.hidden && frameRequest === null) {
              frameRequest = window.requestAnimationFrame(inspect);
            }
          };

          // Keep the original timeout across visibility changes. A resumed
          // document must prove the same root is visible for two fresh frames.
          const updateVisibility = () => {
            pause();
            if (stopped || document.hidden) return;
            if (!document.documentElement) {
              frameRequest = window.requestAnimationFrame(updateVisibility);
              return;
            }
            observer = new MutationObserver(schedule);
            observer.observe(document.documentElement, {
              attributes: true,
              attributeFilter: ['class', 'hidden', 'style'],
              childList: true,
              subtree: true,
            });
            schedule();
          };
          window.addEventListener('pagehide', stop, { capture: true, once: true });
          timeout = window.setTimeout(
            () => finish('\#(NotionUsefulContentState.timedOut.rawValue)'),
            \#(timeoutMilliseconds)
          );
          document.addEventListener('visibilitychange', updateVisibility);
          updateVisibility();
        })();
        """#
    }
}
