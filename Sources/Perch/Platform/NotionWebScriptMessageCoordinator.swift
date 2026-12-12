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
final class NotionWebScriptMessageCoordinator {
    weak var delegate: (any NotionWebScriptMessageHandling)?
    private(set) var generation: UInt = 0

    private let removeBridges: NotionWebActivityBridgeRemover
    private var activityHandler: WeakNotionEditorActivityMessageHandler?
    private var scrollHandler: WeakNotionScrollMessageHandler?
    private var usefulContentHandler: WeakNotionUsefulContentMessageHandler?

    init(
        removeBridges: @escaping NotionWebActivityBridgeRemover =
            NotionWebScriptMessageCoordinator.removeAllBridges(from:)
    ) {
        self.removeBridges = removeBridges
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
        generation &+= 1
        let activityHandler = WeakNotionEditorActivityMessageHandler(
            generation: generation
        )
        activityHandler.delegate = delegate
        let scrollHandler = WeakNotionScrollMessageHandler(generation: generation)
        scrollHandler.delegate = delegate
        let usefulContentHandler = WeakNotionUsefulContentMessageHandler(generation: generation)
        usefulContentHandler.delegate = delegate
        self.activityHandler = activityHandler
        self.scrollHandler = scrollHandler
        self.usefulContentHandler = usefulContentHandler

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
        removeBridges(controller)
        generation &+= 1
    }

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
