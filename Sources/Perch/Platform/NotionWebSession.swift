import AppKit
import Carbon.HIToolbox
import Combine
import WebKit

typealias NotionWebRequestLoader = @MainActor (WKWebView, URLRequest) -> Void
typealias NotionWebViewFactory = @MainActor () -> WKWebView
typealias NotionWebScrollRestorer = @MainActor (WKWebView, DurablePageRestoration) -> Void
typealias NotionWebScrollJavaScriptCaller = @MainActor (
    WKWebView,
    String,
    [String: Any]
) async throws -> Any?
typealias NotionUsefulContentDocumentIdentifierReader = @MainActor (
    WKWebView,
    @escaping @MainActor (UUID?) -> Void
) -> Void
typealias NotionWebEvictionScheduler = @MainActor (
    TimeInterval,
    @escaping @MainActor () -> Void
) -> AnyCancellable
typealias NotionWebAttachmentScheduler = @MainActor (
    @escaping @MainActor () -> Void
) -> Void
typealias NotionWebURLObservationInvalidator = @MainActor (NSKeyValueObservation) -> Void
typealias NotionWebSnapshotCapturer = @MainActor (
    WKWebView,
    @escaping @MainActor (NSImage?) -> Void
) -> Void
typealias NotionWebFootprintReader = @MainActor (WKWebView) -> UInt64?

struct NotionSPANavigationRequest: Equatable, Sendable {
    let requestID: UUID
    let targetPageID: String
    let targetURL: URL
    let targetRelativePath: String
    let targetHyphenatedID: String?
}

typealias NotionWebSPANavigator = @MainActor (
    WKWebView,
    NotionSPANavigationRequest,
    @escaping @MainActor (Bool) -> Void
) -> Void

@MainActor
protocol NotionPageLoading: AnyObject {
    var webViewRetention: WebViewRetention { get }
    func activate(page: NotionPageReference)
    func activate(page: NotionPageReference, restoration: DurablePageRestoration?)
    func activate(customURL: CustomPinnedURL)
    func reloadPinnedPage(_ page: NotionPageReference)
    func reloadCustomPinnedURL(_ url: CustomPinnedURL)
    func createNewPage()
    func reselect(page: NotionPageReference)
    func panelDidShow()
    func panelDidHide()
    func prewarmIfEvicted()
    func beginShortcutPresentationMeasurement(
        signposter: any PerformanceSignposting,
        token: PerformanceIntervalToken?,
        retention: WebViewRetention
    )
}

extension NotionPageLoading {
    var webViewRetention: WebViewRetention {
        .unknown
    }

    func activate(page: NotionPageReference, restoration _: DurablePageRestoration?) {
        activate(page: page)
    }

    func activate(customURL _: CustomPinnedURL) {}
    func reloadCustomPinnedURL(_: CustomPinnedURL) {}
    func createNewPage() {}
    func reselect(page _: NotionPageReference) {}
    func panelDidShow() {}
    func panelDidHide() {}
    func prewarmIfEvicted() {}
    func beginShortcutPresentationMeasurement(
        signposter _: any PerformanceSignposting,
        token _: PerformanceIntervalToken?,
        retention _: WebViewRetention
    ) {}
}

@MainActor
enum NotionWebSessionState: Equatable {
    case unloaded
    case loading
    case active
    case suspended
    case offline
    case failed(String)
}

enum NotionMemoryPressureLevel: Equatable {
    case warning
    case critical
}

@MainActor
final class NotionWebSession: NSObject, NotionPageLoading, ObservableObject,
    NotionWebScriptMessageHandling, AgentStreamTarget, OfflineScratchpadInsertionTarget
{
    private enum WebContentRecoveryState: Equatable {
        case ready
        case attempting(pageID: String)
        case failed(pageID: String)
    }

    private struct PendingSPANavigation {
        let requestID: UUID
        let targetPage: NotionPageReference
        let fallbackPlan: NotionPageStateRestorationCoordinator.RestorationPlan
        let webView: WKWebView
        let generation: UInt
        var timeout: AnyCancellable?
    }

    @MainActor
    private final class WebViewSlot {
        let webView: WKWebView
        let scriptMessageCoordinator: NotionWebScriptMessageCoordinator
        var bridgeGeneration: UInt = 0
        var urlObservation: NSKeyValueObservation?
        var titleObservation: NSKeyValueObservation?
        var page: NotionPageReference?
        var loadedPageID: String?
        var loadedRequestURL: URL?
        var detachedPageID: String?
        var webContentRecoveryState: WebContentRecoveryState = .ready
        var deferredRendererRecoveryPageID: String?
        var savedEditorSelection: (
            pageID: String,
            snapshot: NotionEditorSelectionSnapshot
        )?
        var sessionState: NotionWebSessionState = .unloaded
        var lastAccessedOrder: UInt64

        init(
            webView: WKWebView,
            scriptMessageCoordinator: NotionWebScriptMessageCoordinator,
            lastAccessedOrder: UInt64
        ) {
            self.webView = webView
            self.scriptMessageCoordinator = scriptMessageCoordinator
            self.lastAccessedOrder = lastAccessedOrder
        }
    }

    @Published private(set) var webView: WKWebView?
    @Published private(set) var pooledWebViews: [WKWebView] = []
    @Published private(set) var coldWakeSnapshotImage: NSImage?
    @Published private(set) var offlineSnapshot: PageBitmapSnapshot?
    @Published private(set) var isNetworkOffline = false
    @Published private(set) var offlineReloadConfirmationPending = false
    @Published private(set) var currentPageZoom: Double = PageZoomPolicy.defaultZoom
    @Published private(set) var zoomFeedbackToken: UInt = 0
    var state: NotionWebSessionState {
        lifecycleController.state
    }

    @Published private(set) var browserLoginState: NotionBrowserLoginState = .idle
    @Published private(set) var isTypingInPage = false
    private(set) var activePage: NotionPageReference?
    @Published private(set) var activeCustomURL: CustomPinnedURL?
    var onPageResolved: (@MainActor (NotionPageReference) -> Void)?
    var onOfflineNewPageRequested: (@MainActor () -> Void)?
    private(set) var isCreatingNewPage = false
    static let newPageURL = URL(string: "https://www.notion.so/new")!
    private let openURL: @MainActor (URL) -> Void
    private let browserLogin: NotionBrowserLoginCoordinator
    private let loadRequest: NotionWebRequestLoader
    private let webViewFactory: NotionWebViewFactory
    private let lifecycleController: NotionWebLifecycleController
    private let navigationDecisionPolicy = NotionWebNavigationPolicy()
    private let popupCoordinator: any NotionWebPopupCoordinating
    private let pageStateRestoration = NotionPageStateRestorationCoordinator()
    private let pauseMedia: @MainActor (WKWebView) -> Void
    private let stopLoading: @MainActor (WKWebView) -> Void
    private let interactionStateReader: @MainActor (WKWebView) -> Any?
    private let interactionStateWriter: @MainActor (WKWebView, Any) -> Void
    private let endEditing: @MainActor (WKWebView) -> Void
    private let scrollRestorer: NotionWebScrollRestorer
    private let selectionEvaluator: NotionEditorSelectionEvaluator
    private let scheduleAfterAttachment: NotionWebAttachmentScheduler
    private let focusWebView: @MainActor (WKWebView) -> Void
    private let commandPaletteShortcutSender: @MainActor (WKWebView) -> Void
    private let invalidateURLObservation: NotionWebURLObservationInvalidator
    private let removeActivityBridge: NotionWebActivityBridgeRemover
    private let usefulContentDocumentIdentifierReader:
        NotionUsefulContentDocumentIdentifierReader
    private let performanceSignposter: (any PerformanceSignposting)?
    private let snapshotStore: NotionPageSnapshotStore
    private let snapshotCapturer: NotionWebSnapshotCapturer
    private let webContentFootprintReader: NotionWebFootprintReader
    private let scheduleColdWakeSnapshotFallback: NotionWebEvictionScheduler
    private let coldWakeSnapshotFallbackDelay: TimeInterval
    private let spaNavigator: NotionWebSPANavigator
    private let spaNavigationTimeout: TimeInterval
    private let offlineSPANavigationTimeout: TimeInterval
    private let scheduleSPANavigationTimeout: NotionWebEvictionScheduler
    private let workingSetPolicy: PageWorkingSetPolicy
    private let hotWebViewPoolCapacity: Int
    private let pageZoomStore: any PageZoomPersisting
    private let compactPiPStyleApplicator: @MainActor (WKWebView, Bool) -> Void
    private let connectivityMonitor: any NetworkConnectivityMonitoring
    private(set) var compactPiPModeEnabled: Bool
    private var hotPoolEligiblePageIDs: Set<String> = []
    private var activeSlot: WebViewSlot?
    private var pooledSlots: [WebViewSlot] = []
    private var poolAccessClock: UInt64 = 0
    private var bridgeGenerationCounter: UInt = 0
    private var pendingSPANavigation: PendingSPANavigation?
    private var spaSwitchToken: PerformanceIntervalToken?
    private var reusableForSPANavigation = false
    private var snapshotCaptureGeneration: UInt = 0
    private var coldWakeSnapshotFallbackTimer: AnyCancellable?
    private var coldWakeSnapshotGeneration: UInt = 0
    private var lifecycleObservation: AnyCancellable?
    private var connectivityObservation: AnyCancellable?
    private var pageReportedOffline = false
    private var pendingReconnectReload = false
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    /// The page or custom URL whose renderer died while the panel was hidden.
    /// It reloads on the next show.
    private var deferredRendererRecoveryPageID: String?
    private var panelIsVisible: Bool {
        lifecycleController.isVisible
    }

    private var loadedPageID: String?
    private var loadedRequestURL: URL?
    /// The page the reused view showed before the latest page switch. Until a
    /// navigation away from it commits, the view can still report that page's URL,
    /// for example when the new load fails and WebKit reverts `url`. Adopting it
    /// would silently switch back to the page the person just left.
    private var detachedPageID: String?
    private var webContentRecoveryState = WebContentRecoveryState.ready
    private var restorationToken: PerformanceIntervalToken?
    private var navigationRequestToCommitToken: PerformanceIntervalToken?
    private var commitToUsefulContentToken: PerformanceIntervalToken?
    private var interactionStateRestoreToUsefulContentToken: PerformanceIntervalToken?
    private var rendererRecoveryToUsefulContentToken: PerformanceIntervalToken?
    private var usefulContentMeasurementGeneration: UInt = 0
    private var pendingUsefulContentMessage: NotionUsefulContentMessage?
    private var completedUsefulContentDocumentID: UUID?
    private var shortcutPresentationMeasurement: (
        signposter: any PerformanceSignposting,
        token: PerformanceIntervalToken?,
        retention: WebViewRetention
    )?
    var onRestorationCaptured: (@MainActor (DurablePageRestoration) -> Void)?
    private let scheduleCaptureTimeout: NotionWebEvictionScheduler
    private var captureTimeout: AnyCancellable?
    private var attachmentGeneration: UInt = 0
    private var selectionCaptureGeneration = 0
    private var savedEditorSelection: (
        pageID: String,
        snapshot: NotionEditorSelectionSnapshot
    )?

    func rememberCurrentEditorCursor(completion: @escaping @MainActor (Bool) -> Void = { _ in }) {
        guard let webView, let pageID = activePage?.pageID,
              loadedPageID == pageID, Self.isTrustedSelectionContext(webView, pageID: pageID)
        else { completion(false); return }
        let generation = selectionCaptureGeneration
        selectionEvaluator(webView, .capture) { [weak self, weak webView] result in
            guard let self, let webView,
                  self.selectionCaptureGeneration == generation,
                  self.webView === webView,
                  self.activePage?.pageID == pageID,
                  self.loadedPageID == pageID,
                  case let .success(value) = result,
                  let snapshot = NotionEditorSelectionSnapshot(javaScriptValue: value)
            else { completion(false); return }
            self.savedEditorSelection = (pageID, snapshot)
            completion(true)
        }
    }

    func insertAtSavedEditorCursor(
        _ text: String,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        mutateSavedEditorCursor(text: text, mode: .insertText, completion: completion)
    }

    func pasteMarkdownAtSavedEditorCursor(
        _ markdown: String,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        mutateSavedEditorCursor(text: markdown, mode: .pasteMarkdown, completion: completion)
    }

    private enum SavedCursorMutationMode {
        case insertText
        case pasteMarkdown
    }

    private func mutateSavedEditorCursor(
        text: String,
        mode: SavedCursorMutationMode,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        guard !text.isEmpty, let webView, let pageID = activePage?.pageID,
              loadedPageID == pageID, savedEditorSelection?.pageID == pageID,
              let snapshot = savedEditorSelection?.snapshot,
              Self.isTrustedSelectionContext(webView, pageID: pageID)
        else { completion(false); return }
        let evaluation: NotionEditorSelectionEvaluation =
            switch mode {
            case .insertText:
                .insert(text, at: snapshot)
            case .pasteMarkdown:
                .pasteMarkdown(text, at: snapshot)
            }
        selectionEvaluator(webView, evaluation) { [weak self] result in
            guard let self,
                  case let .success(value) = result,
                  let nextSnapshot = NotionEditorSelectionSnapshot(javaScriptValue: value),
                  self.activePage?.pageID == pageID,
                  self.loadedPageID == pageID,
                  self.webView === webView
            else {
                completion(false)
                return
            }
            self.savedEditorSelection = (pageID, nextSnapshot)
            completion(true)
        }
    }

    var browsingMode: WebBrowsingMode {
        activeCustomURL == nil ? .notion : .customPinned
    }

    var isShowingCustomURL: Bool {
        activeCustomURL != nil
    }

    var isAgentStreamTargetAvailable: Bool {
        guard activeCustomURL == nil, let pageID = activePage?.pageID else { return false }
        return loadedPageID == pageID && webView != nil
    }

    var canAcceptScratchpadInsertion: Bool {
        guard activeCustomURL == nil,
              state == .active,
              webView != nil,
              webContentRecoveryState == .ready,
              let pageID = activePage?.pageID
        else {
            return false
        }
        return loadedPageID == pageID
    }

    func appendMarkdownToActivePage(
        _ markdown: String,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        let trimmed = markdown.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              canAcceptScratchpadInsertion,
              let webView,
              let pageID = activePage?.pageID,
              Self.isTrustedSelectionContext(webView, pageID: pageID)
        else {
            completion(false)
            return
        }

        let fallbackAppend: @MainActor () -> Void = { [weak self, weak webView] in
            guard let self,
                  let webView,
                  self.webView === webView,
                  self.activePage?.pageID == pageID,
                  self.loadedPageID == pageID
            else {
                completion(false)
                return
            }
            self.selectionEvaluator(webView, .appendMarkdownToPage(trimmed)) { result in
                if case let .success(value) = result, (value as? Bool) == true {
                    completion(true)
                } else {
                    completion(false)
                }
            }
        }

        if savedEditorSelection?.pageID == pageID {
            pasteMarkdownAtSavedEditorCursor(trimmed) { inserted in
                if inserted {
                    completion(true)
                } else {
                    fallbackAppend()
                }
            }
            return
        }

        rememberCurrentEditorCursor { [weak self] remembered in
            guard let self else {
                completion(false)
                return
            }
            if remembered {
                self.pasteMarkdownAtSavedEditorCursor(trimmed) { inserted in
                    if inserted {
                        completion(true)
                    } else {
                        fallbackAppend()
                    }
                }
            } else {
                fallbackAppend()
            }
        }
    }

    var agentStreamOpaquePageID: String? {
        activeCustomURL == nil ? activePage?.pageID : nil
    }

    var shouldHostWebView: Bool {
        lifecycleController.shouldHostWebView(hasWebView: webView != nil)
    }

    var webViewRetention: WebViewRetention {
        webView == nil ? .evicted : .warm
    }

    var webViewPoolCount: Int {
        pooledSlots.count
    }

    /// Page IDs of parked non-active pooled views, ordered least-recently-used first.
    var inactivePooledPageIDs: [String] {
        inactiveSlotsInLRUOrder().compactMap(\.loadedPageID)
    }

    private var currentBridgeGeneration: UInt {
        activeSlot?.bridgeGeneration ?? 0
    }

    /// Updates the set of pinned / daily-driver page IDs eligible to stay warm in
    /// the bounded LRU `WKWebView` pool.
    func updateHotPoolPageIDs(_ pageIDs: Set<String>) {
        hotPoolEligiblePageIDs = Set(pageIDs.map { workingSetPolicy.canonicalID($0) })
    }

    var activeZoomDestinationKey: String? {
        if let activeCustomURL {
            return PageZoomPolicy.destinationKey(customURL: activeCustomURL)
        }
        if let pageID = activePage?.pageID ?? loadedPageID {
            return PageZoomPolicy.destinationKey(pageID: pageID)
        }
        return nil
    }

    var canZoom: Bool {
        activeZoomDestinationKey != nil && webView != nil
    }

    func zoomIn() {
        setPageZoom(PageZoomPolicy.zoomIn(from: currentPageZoom), announceFeedback: true)
    }

    func zoomOut() {
        setPageZoom(PageZoomPolicy.zoomOut(from: currentPageZoom), announceFeedback: true)
    }

    func resetZoom() {
        setPageZoom(PageZoomPolicy.defaultZoom, announceFeedback: true)
    }

    func setPageZoom(_ zoom: Double, announceFeedback: Bool = false) {
        guard let key = activeZoomDestinationKey else { return }
        let clamped = PageZoomPolicy.clamped(zoom)
        pageZoomStore.setZoom(clamped, for: key)
        if abs(currentPageZoom - clamped) >= PageZoomPolicy.equalityTolerance {
            currentPageZoom = clamped
        }
        if let webView {
            applyPageZoom(clamped, to: webView)
        }
        if announceFeedback {
            zoomFeedbackToken &+= 1
        }
    }

    func setCompactPiPModeEnabled(_ enabled: Bool) {
        guard compactPiPModeEnabled != enabled else { return }
        compactPiPModeEnabled = enabled
        for slot in pooledSlots {
            compactPiPStyleApplicator(slot.webView, enabled)
        }
    }

    static func applyCompactPiPStyle(to webView: WKWebView, enabled: Bool) {
        webView.evaluateJavaScript(
            NotionCompactPiPStyle.applyScript(enabled: enabled),
            in: nil,
            in: NotionBridgeContentWorld.world
        ) { _ in }
    }

    private func applyStoredZoom(to targetWebView: WKWebView? = nil) {
        let resolved: Double
        if let key = activeZoomDestinationKey {
            resolved = pageZoomStore.zoom(for: key)
        } else {
            resolved = PageZoomPolicy.defaultZoom
        }
        if abs(currentPageZoom - resolved) >= PageZoomPolicy.equalityTolerance {
            currentPageZoom = resolved
        }
        if let view = targetWebView ?? webView {
            applyPageZoom(resolved, to: view)
        }
    }

    private func applyPageZoom(_ zoom: Double, to webView: WKWebView) {
        let target = CGFloat(PageZoomPolicy.clamped(zoom))
        if abs(webView.pageZoom - target) >= CGFloat(PageZoomPolicy.equalityTolerance) {
            webView.pageZoom = target
        }
    }

    private func applyCompactPiPStyleIfNeeded(to webView: WKWebView) {
        guard activeCustomURL == nil else { return }
        compactPiPStyleApplicator(webView, compactPiPModeEnabled)
    }

    #if PERCH_DEVELOPER
    /// What the diagnostics HUD shows about the live web view.
    var developerDiagnosticsSnapshot: NotionWebDiagnosticsSnapshot {
        NotionWebDiagnosticsSnapshot(
            state: state,
            retention: webViewRetention,
            panelIsVisible: panelIsVisible,
            isTypingInPage: isTypingInPage,
            activePageID: activePage?.pageID,
            isShowingCustomURL: isShowingCustomURL,
            interactionStateCount: pageStateRestoration.interactionStateCount,
            webContentProcessID: webView.flatMap(WebContentProcessIdentifier.read(from:))
        )
    }
    #endif

    init(
        webView: WKWebView? = nil,
        openURL: @escaping @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) },
        browserAuthenticationSessionFactory:
            @escaping NotionBrowserAuthenticationSessionFactory = {
                url,
                callbackScheme,
                anchor,
                completion in
                SystemNotionBrowserAuthenticationSession(
                    url: url,
                    callbackScheme: callbackScheme,
                    anchor: anchor,
                    completion: completion
                )
            },
        browserLoginPresentationAnchor: @escaping @MainActor (WKWebView) -> NSWindow? = {
            $0.window
        },
        browserLoginCurrentURL: @escaping @MainActor (WKWebView) -> URL? = {
            $0.url
        },
        browserHandoffRedeemer: @escaping NotionBrowserHandoffRedeemer = {
            webView,
            code,
            completion in
            NotionBrowserHandoffRedemption.redeem(
                in: webView,
                code: code,
                completion: completion
            )
        },
        scheduleBrowserLoginTimeout: @escaping NotionWebEvictionScheduler =
            NotionWebSession.scheduleOnMainActor(after:action:),
        loadRequest: @escaping NotionWebRequestLoader = { webView, request in
            webView.load(request)
        },
        popupCoordinator: (any NotionWebPopupCoordinating)? = nil,
        webViewFactory: @escaping NotionWebViewFactory = { NotionWebSession.makeWebView() },
        pauseMedia: @escaping @MainActor (WKWebView) -> Void = { webView in
            Task { @MainActor in
                await webView.pauseAllMediaPlayback()
            }
        },
        stopLoading: @escaping @MainActor (WKWebView) -> Void = { $0.stopLoading() },
        interactionStateReader: @escaping @MainActor (WKWebView) -> Any? = {
            $0.interactionState
        },
        interactionStateWriter: @escaping @MainActor (WKWebView, Any) -> Void = {
            $0.interactionState = $1
        },
        endEditing: @escaping @MainActor (WKWebView) -> Void = { webView in
            webView.window?.endEditing(for: webView)
            _ = webView.window?.makeFirstResponder(nil)
        },
        scrollRestorer: @escaping NotionWebScrollRestorer = {
            webView,
            restoration in
            NotionWebSession.restoreScroll(in: webView, restoration: restoration)
        },
        selectionEvaluator: @escaping NotionEditorSelectionEvaluator = {
            webView,
            evaluation,
            completion in
            webView.evaluateJavaScript(evaluation.script) { value, error in
                MainActor.assumeIsolated {
                    if let error {
                        completion(.failure(error))
                    } else {
                        completion(.success(value))
                    }
                }
            }
        },
        scheduleCaptureTimeout: @escaping NotionWebEvictionScheduler =
            NotionWebSession.scheduleOnMainActor(after:action:),
        scheduleAfterAttachment: @escaping NotionWebAttachmentScheduler = { action in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    action()
                }
            }
        },
        focusWebView: @escaping @MainActor (WKWebView) -> Void = { webView in
            _ = webView.window?.makeFirstResponder(webView)
        },
        commandPaletteShortcutSender: @escaping @MainActor (WKWebView) -> Void =
            sendCommandPaletteShortcut(to:),
        invalidateURLObservation: @escaping NotionWebURLObservationInvalidator = {
            $0.invalidate()
        },
        removeActivityBridge: @escaping NotionWebActivityBridgeRemover =
            NotionWebScriptMessageCoordinator.removeAllBridges(from:),
        usefulContentDocumentIdentifierReader:
            @escaping NotionUsefulContentDocumentIdentifierReader = { webView, completion in
                // The ID lives in the bridge's isolated world, so read it there.
                webView.evaluateJavaScript(
                    NotionUsefulContentBridge.documentIdentifierExpression,
                    in: nil,
                    in: NotionBridgeContentWorld.world
                ) { result in
                    MainActor.assumeIsolated {
                        let documentID = (try? result.get() as? String)
                            .flatMap(UUID.init(uuidString:))
                        completion(documentID)
                    }
                }
            },
        performanceSignposter: (any PerformanceSignposting)? = AppPerformanceSignposter.shared,
        hiddenIdleEvictionDelay: TimeInterval = NotionWebSession.hiddenIdleEvictionDelay,
        scheduleHiddenIdleEviction: @escaping NotionWebEvictionScheduler =
            NotionWebSession.scheduleOnMainActor(after:action:),
        hiddenMemoryCheckInterval: TimeInterval = NotionWebSession.hiddenMemoryCheckInterval,
        hiddenMemoryHighWaterBytes: UInt64 = NotionWebSession.hiddenMemoryHighWaterBytes,
        scheduleHiddenMemoryCheck: @escaping NotionWebEvictionScheduler =
            NotionWebSession.scheduleOnMainActor(after:action:),
        webContentFootprintReader: @escaping NotionWebFootprintReader =
            NotionWebSession.readWebContentFootprintBytes(for:),
        snapshotStore: NotionPageSnapshotStore? = nil,
        snapshotCapturer: @escaping NotionWebSnapshotCapturer =
            NotionWebSession.captureSnapshot(of:completion:),
        coldWakeSnapshotFallbackDelay: TimeInterval = NotionWebSession.coldWakeSnapshotFallbackDelay,
        scheduleColdWakeSnapshotFallback: @escaping NotionWebEvictionScheduler =
            NotionWebSession.scheduleOnMainActor(after:action:),
        spaNavigator: @escaping NotionWebSPANavigator =
            NotionWebSession.performSPANavigation(in:request:completion:),
        spaNavigationTimeout: TimeInterval = NotionWebSession.spaNavigationTimeout,
        offlineSPANavigationTimeout: TimeInterval = NotionWebSession.defaultOfflineSPANavigationTimeout,
        scheduleSPANavigationTimeout: @escaping NotionWebEvictionScheduler =
            NotionWebSession.scheduleOnMainActor(after:action:),
        hotWebViewPoolCapacity: Int = NotionWebSession.defaultHotWebViewPoolCapacity,
        workingSetPolicy: PageWorkingSetPolicy = .standard,
        pageZoomStore: any PageZoomPersisting = PageZoomStore(),
        compactPiPModeEnabled: Bool = PanelOverlayPreferences.default.compactPiPModeEnabled,
        compactPiPStyleApplicator: @escaping @MainActor (WKWebView, Bool) -> Void =
            NotionWebSession.applyCompactPiPStyle(to:enabled:),
        connectivityMonitor: (any NetworkConnectivityMonitoring)? = nil
    ) {
        self.webView = nil
        self.scheduleCaptureTimeout = scheduleCaptureTimeout
        self.openURL = openURL
        browserLogin = NotionBrowserLoginCoordinator(
            makeSession: browserAuthenticationSessionFactory,
            presentationAnchor: browserLoginPresentationAnchor,
            currentURL: browserLoginCurrentURL,
            redeem: browserHandoffRedeemer,
            scheduleTimeout: scheduleBrowserLoginTimeout
        )
        self.loadRequest = loadRequest
        self.popupCoordinator = popupCoordinator
            ?? NotionWebPopupCoordinator(openURL: openURL)
        self.webViewFactory = webViewFactory
        var footprintReaderBox: (@MainActor () -> UInt64?)?
        lifecycleController = NotionWebLifecycleController(
            idleDelay: hiddenIdleEvictionDelay,
            scheduleEviction: scheduleHiddenIdleEviction,
            memoryCheckInterval: hiddenMemoryCheckInterval,
            memoryHighWaterBytes: hiddenMemoryHighWaterBytes,
            scheduleMemoryCheck: scheduleHiddenMemoryCheck,
            readMemoryFootprintBytes: { footprintReaderBox?() }
        )
        self.pauseMedia = pauseMedia
        self.stopLoading = stopLoading
        self.interactionStateReader = interactionStateReader
        self.interactionStateWriter = interactionStateWriter
        self.endEditing = endEditing
        self.scrollRestorer = scrollRestorer
        self.selectionEvaluator = selectionEvaluator
        self.scheduleAfterAttachment = scheduleAfterAttachment
        self.focusWebView = focusWebView
        self.commandPaletteShortcutSender = commandPaletteShortcutSender
        self.invalidateURLObservation = invalidateURLObservation
        self.removeActivityBridge = removeActivityBridge
        self.usefulContentDocumentIdentifierReader =
            usefulContentDocumentIdentifierReader
        self.performanceSignposter = performanceSignposter
        self.snapshotStore = snapshotStore ?? NotionPageSnapshotStore()
        self.snapshotCapturer = snapshotCapturer
        self.webContentFootprintReader = webContentFootprintReader
        self.coldWakeSnapshotFallbackDelay = coldWakeSnapshotFallbackDelay
        self.scheduleColdWakeSnapshotFallback = scheduleColdWakeSnapshotFallback
        self.spaNavigator = spaNavigator
        self.spaNavigationTimeout = spaNavigationTimeout
        self.offlineSPANavigationTimeout = offlineSPANavigationTimeout
        self.scheduleSPANavigationTimeout = scheduleSPANavigationTimeout
        self.workingSetPolicy = workingSetPolicy
        self.hotWebViewPoolCapacity = max(1, hotWebViewPoolCapacity)
        self.pageZoomStore = pageZoomStore
        self.compactPiPModeEnabled = compactPiPModeEnabled
        self.compactPiPStyleApplicator = compactPiPStyleApplicator
        self.connectivityMonitor = connectivityMonitor
            ?? StaticNetworkConnectivityMonitor(status: .online)
        super.init()
        let initialConnectivity = self.connectivityMonitor.status
        lifecycleController.setOffline(initialConnectivity.isOffline)
        isNetworkOffline = initialConnectivity.isOffline
        connectivityObservation = self.connectivityMonitor.statusPublisher
            .dropFirst()
            .sink { [weak self] status in
                self?.handleConnectivityStatusChange(status)
            }
        footprintReaderBox = { [weak self] in
            self?.totalWebContentFootprintBytes()
        }
        browserLogin.onStateChange = { [weak self] state in
            self?.browserLoginState = state
        }
        browserLogin.onRestore = { [weak self] page in
            self?.load(page.canonicalURL, pageID: page.pageID)
        }
        browserLogin.currentPage = { [weak self] in self?.activePage }
        browserLogin.currentView = { [weak self] in self?.webView }
        lifecycleObservation = lifecycleController.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        lifecycleController.onEvictionRequested = { [weak self] in
            self?.tearDownEvictedWebView()
        }
        lifecycleController.onMemoryThresholdExceeded = { [weak self] in
            self?.evictLeastRecentlyUsedInactiveSlot() ?? false
        }
        if let webView {
            let slot = registerSlot(for: webView)
            activateSlot(slot)
        }
        installMemoryPressureSource()
    }

    private func nextPoolAccessOrder() -> UInt64 {
        poolAccessClock &+= 1
        return poolAccessClock
    }

    private func registerSlot(for webView: WKWebView) -> WebViewSlot {
        let coordinator = NotionWebScriptMessageCoordinator(
            removeBridges: removeActivityBridge,
            nextGeneration: { [weak self] in
                guard let self else { return 0 }
                self.bridgeGenerationCounter &+= 1
                return self.bridgeGenerationCounter
            }
        )
        coordinator.delegate = self
        let slot = WebViewSlot(
            webView: webView,
            scriptMessageCoordinator: coordinator,
            lastAccessedOrder: nextPoolAccessOrder()
        )
        attachBridgesAndObservers(to: slot)
        pooledSlots.append(slot)
        syncPublishedPooledWebViews()
        return slot
    }

    private func attachBridgesAndObservers(to slot: WebViewSlot) {
        let webView = slot.webView
        let generation = slot.scriptMessageCoordinator.install(
            in: webView.configuration.userContentController
        )
        slot.bridgeGeneration = generation
        webView.navigationDelegate = self
        webView.uiDelegate = self
        if let dropWebView = webView as? ExternalDropActivatingWebView {
            dropWebView.onReloadRequested = { [weak self, weak webView] in
                guard let self, let webView, self.isCurrent(webView) else { return false }
                return self.interceptOfflineReloadIfNeeded()
            }
        }
        slot.urlObservation = webView.observe(\.url, options: [.new]) { [weak self] webView, _ in
            MainActor.assumeIsolated {
                self?.browserLoginRouteDidChange(to: webView.url)
                self?.adoptResolvedPage(
                    at: webView.url,
                    from: webView,
                    generation: generation
                )
                self?.retryPendingUsefulContentMessage()
            }
        }
        slot.titleObservation = webView.observe(\.title, options: [.new]) { [weak self] webView, _ in
            MainActor.assumeIsolated {
                self?.adoptResolvedPage(
                    at: webView.url,
                    from: webView,
                    generation: generation,
                    documentTitle: webView.title
                )
            }
        }
    }

    private func syncPublishedPooledWebViews() {
        let views = pooledSlots.map(\.webView)
        if pooledWebViews.count != views.count
            || zip(pooledWebViews, views).contains(where: { $0 !== $1 })
        {
            pooledWebViews = views
        }
    }

    private func saveActiveSlotState(
        page: NotionPageReference? = nil,
        sessionState: NotionWebSessionState? = nil
    ) {
        guard let activeSlot else { return }
        if let page {
            activeSlot.page = page
        }
        activeSlot.loadedPageID = loadedPageID
        activeSlot.loadedRequestURL = loadedRequestURL
        activeSlot.detachedPageID = detachedPageID
        activeSlot.webContentRecoveryState = webContentRecoveryState
        activeSlot.deferredRendererRecoveryPageID = deferredRendererRecoveryPageID
        activeSlot.savedEditorSelection = savedEditorSelection
        if let sessionState {
            activeSlot.sessionState = sessionState
        }
    }

    private func activateSlot(_ slot: WebViewSlot) {
        slot.lastAccessedOrder = nextPoolAccessOrder()
        activeSlot = slot
        webView = slot.webView
        loadedPageID = slot.loadedPageID
        loadedRequestURL = slot.loadedRequestURL
        detachedPageID = slot.detachedPageID
        webContentRecoveryState = slot.webContentRecoveryState
        deferredRendererRecoveryPageID = slot.deferredRendererRecoveryPageID
        savedEditorSelection = slot.savedEditorSelection
        syncPublishedPooledWebViews()
        applyStoredZoom(to: slot.webView)
        applyCompactPiPStyleIfNeeded(to: slot.webView)
    }

    private func refreshDOMBridges(afterTerminationOf webView: WKWebView) {
        guard let slot = activeSlot, slot.webView === webView else { return }
        if let urlObservation = slot.urlObservation {
            invalidateURLObservation(urlObservation)
            slot.urlObservation = nil
        }
        slot.titleObservation?.invalidate()
        slot.titleObservation = nil
        slot.scriptMessageCoordinator.remove(from: webView.configuration.userContentController)
        attachBridgesAndObservers(to: slot)
    }

    @discardableResult
    private func ensureWebView() -> WKWebView {
        if let activeSlot {
            return activeSlot.webView
        }
        let constructionToken = performanceSignposter?.begin(.webViewConstruction)
        let webView = webViewFactory()
        let slot = registerSlot(for: webView)
        activateSlot(slot)
        performanceSignposter?.end(constructionToken, outcome: .success)
        return webView
    }

    /// Long-idle safety cap before a hidden panel gives its renderer back when
    /// memory pressure and RSS thresholds have not already triggered eviction.
    static let hiddenIdleEvictionDelay: TimeInterval = 4 * 60 * 60

    /// How often a hidden panel checks its `WebContent` physical memory footprint.
    static let hiddenMemoryCheckInterval: TimeInterval = 15 * 60

    /// Physical footprint ceiling above which a stashed `WebContent` process is
    /// evicted on the next periodic check.
    static let hiddenMemoryHighWaterBytes: UInt64 = 900 * 1024 * 1024

    /// Maximum time a cold-wake snapshot remains visible after `didFinish` on a
    /// Notion page if the useful-content DOM probe has not reported yet.
    static let coldWakeSnapshotFallbackDelay: TimeInterval = 3.0

    /// Maximum time to wait for an in-page Notion SPA route transition before
    /// falling back to a full `WKWebView.load(URLRequest)`.
    static let spaNavigationTimeout: TimeInterval = 0.35

    /// Longer SPA timeout while offline because IndexedDB-backed page reads can
    /// take slightly longer than warm in-memory transitions.
    static let defaultOfflineSPANavigationTimeout: TimeInterval = 1.2

    /// Default bounded number of live `WKWebView` instances kept warm in the
    /// hot LRU pool for top pinned pages.
    static let defaultHotWebViewPoolCapacity = PageWorkingSetPolicy.defaultHotWebViewPoolLimit

    static func performSPANavigation(
        in webView: WKWebView,
        request: NotionSPANavigationRequest,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        Task { @MainActor [weak webView] in
            guard let webView else {
                completion(false)
                return
            }
            let watcherArgs: [String: Any] = [
                "requestID": request.requestID.uuidString,
                "targetPageID": request.targetPageID,
                "targetHyphenatedID": request.targetHyphenatedID ?? "",
                "timeoutMilliseconds": Int(Self.spaNavigationTimeout * 1_000) + 150,
            ]
            _ = try? await webView.callAsyncJavaScript(
                NotionSPANavigationBridge.startWatcherScript,
                arguments: watcherArgs,
                in: nil,
                contentWorld: NotionBridgeContentWorld.world
            )
            let dispatchArgs: [String: Any] = [
                "targetPageID": request.targetPageID,
                "targetPath": request.targetRelativePath,
            ]
            let dispatched = (try? await webView.callAsyncJavaScript(
                NotionSPANavigationBridge.dispatchScript,
                arguments: dispatchArgs,
                in: nil,
                contentWorld: .page
            ) as? Bool) ?? false
            completion(dispatched)
        }
    }

    static func readWebContentFootprintBytes(for webView: WKWebView) -> UInt64? {
        guard let pid = WebContentProcessIdentifier.read(from: webView) else {
            return nil
        }
        return ProcessResourceReader.read(pid: pid)?.footprintBytes
    }

    private func totalWebContentFootprintBytes() -> UInt64? {
        guard !pooledSlots.isEmpty else { return nil }
        var seenPIDs: Set<pid_t> = []
        var totalBytes: UInt64 = 0
        var hasReading = false
        for slot in pooledSlots {
            if let pid = WebContentProcessIdentifier.read(from: slot.webView) {
                guard seenPIDs.insert(pid).inserted else { continue }
            }
            if let bytes = webContentFootprintReader(slot.webView) {
                totalBytes &+= bytes
                hasReading = true
            }
        }
        return hasReading ? totalBytes : nil
    }

    static func captureSnapshot(
        of webView: WKWebView,
        completion: @escaping @MainActor (NSImage?) -> Void
    ) {
        guard webView.bounds.width > 0, webView.bounds.height > 0 else {
            completion(nil)
            return
        }
        let configuration = WKSnapshotConfiguration()
        configuration.afterScreenUpdates = false
        webView.takeSnapshot(with: configuration) { image, _ in
            MainActor.assumeIsolated {
                completion(image)
            }
        }
    }

    static func scheduleOnMainActor(
        after interval: TimeInterval,
        action: @escaping @MainActor () -> Void
    ) -> AnyCancellable {
        let task = Task { @MainActor in
            try? await Task.sleep(for: .seconds(interval))
            guard !Task.isCancelled else { return }
            action()
        }
        return AnyCancellable { task.cancel() }
    }

    func activate(page: NotionPageReference) {
        activate(page: page, restoration: nil)
    }

    func activate(
        page: NotionPageReference,
        restoration: DurablePageRestoration?
    ) {
        isCreatingNewPage = false
        let wasCustomURL = activeCustomURL != nil
        activeCustomURL = nil
        guard wasCustomURL || activePage?.canonicalURL != page.canonicalURL else {
            return
        }

        cancelPendingSPANavigation(outcome: .cancelled)
        offlineReloadConfirmationPending = false
        captureActivePageSnapshotIfReady()

        // Check for a hot LRU pool hit before disturbing the outgoing view.
        if let targetSlot = hotPoolSlot(for: page.pageID),
           targetSlot !== activeSlot
        {
            if let outgoingPage = activePage, let outgoingWebView = webView {
                browserLogin.cancel()
                invalidateEditorSelection()
                if shouldParkActiveSlot(for: outgoingPage) {
                    parkActiveSlot(outgoingPage)
                } else {
                    if webContentRecoveryState == .ready {
                        captureState(of: outgoingWebView, for: outgoingPage)
                    }
                    if let outgoingSlot = activeSlot {
                        retireSlot(outgoingSlot)
                    }
                }
            } else if wasCustomURL, let outgoingSlot = activeSlot {
                browserLogin.cancel()
                invalidateEditorSelection()
                retireSlot(outgoingSlot)
            }

            let hotSwitchToken = performanceSignposter?.begin(.hotPoolPageSwitch)
            activePage = page
            revealTopControls()
            pageStateRestoration.prepareActivation(of: page, restoration: restoration)
            activateSlot(targetSlot)
            clearColdWakeSnapshot()
            offlineSnapshot = nil
            let targetState: NotionWebSessionState =
                targetSlot.sessionState == .active ? .active : .loading
            if panelIsVisible {
                lifecycleController.setState(targetState)
                if targetState == .active {
                    let targetWebView = targetSlot.webView
                    let targetPageID = page.pageID
                    let generation = attachmentGeneration
                    scheduleAfterAttachment { [weak self, weak targetWebView] in
                        guard let self,
                              self.attachmentGeneration == generation,
                              let targetWebView,
                              self.panelIsVisible,
                              self.webView === targetWebView,
                              self.activePage?.pageID == targetPageID,
                              self.loadedPageID == targetPageID
                        else {
                            return
                        }
                        self.focusWebView(targetWebView)
                    }
                }
            } else {
                snapshotStore.preload(pageID: page.pageID)
                lifecycleController.setState(targetState)
                suspendWebViewIfNeeded()
            }
            performanceSignposter?.end(hotSwitchToken, outcome: .success)
            return
        }

        if let outgoingPage = activePage, let webView {
            browserLogin.cancel()
            invalidateEditorSelection()
            if outgoingPage.pageID == page.pageID {
                pageStateRestoration.discardCachedState(for: page.pageID)
                releaseOutgoingPage(outgoingPage, from: webView, capturingState: false)
            } else if shouldParkActiveSlot(for: outgoingPage) {
                parkActiveSlot(outgoingPage)
                prepareSlotForPoolMiss()
            } else {
                releaseOutgoingPage(outgoingPage, from: webView, capturingState: true)
            }
        } else if wasCustomURL {
            reusableForSPANavigation = false
        }

        activePage = page
        webContentRecoveryState = .ready
        revealTopControls()
        pageStateRestoration.prepareActivation(of: page, restoration: restoration)
        guard panelIsVisible, state != .suspended else {
            if !panelIsVisible {
                snapshotStore.preload(pageID: page.pageID)
                if webView != nil {
                    suspendWebViewIfNeeded()
                }
            }
            return
        }
        restoreOrLoad(page: page)
    }

    func reloadPinnedPage(_ page: NotionPageReference) {
        reloadPinnedPage(page, force: false)
    }

    func reloadPinnedPage(_ page: NotionPageReference, force: Bool) {
        if !force,
           activeCustomURL == nil,
           activePage?.pageID == page.pageID,
           interceptOfflineReloadIfNeeded()
        {
            return
        }
        offlineReloadConfirmationPending = false
        cancelPendingSPANavigation(outcome: .cancelled)
        reusableForSPANavigation = false
        browserLogin.cancel()
        invalidateEditorSelection()
        activeCustomURL = nil
        if let targetSlot = hotPoolSlot(for: page.pageID), targetSlot !== activeSlot {
            if let outgoingPage = activePage, shouldParkActiveSlot(for: outgoingPage) {
                parkActiveSlot(outgoingPage)
            } else if let outgoingSlot = activeSlot {
                if let outgoingPage = activePage, webContentRecoveryState == .ready {
                    captureState(of: outgoingSlot.webView, for: outgoingPage)
                }
                retireSlot(outgoingSlot)
            }
            activateSlot(targetSlot)
        }
        activePage = page
        webContentRecoveryState = .ready
        revealTopControls()
        pageStateRestoration.prepareReload(of: page)
        load(page.canonicalURL, pageID: page.pageID)
    }

    func activate(customURL: CustomPinnedURL) {
        isCreatingNewPage = false
        offlineReloadConfirmationPending = false
        offlineSnapshot = nil
        captureActivePageSnapshotIfReady()
        cancelPendingSPANavigation(outcome: .cancelled)
        reusableForSPANavigation = false
        browserLogin.cancel()
        invalidateEditorSelection()
        if let outgoingPage = activePage, let webView {
            if shouldParkActiveSlot(for: outgoingPage) {
                parkActiveSlot(outgoingPage)
                prepareSlotForPoolMiss()
            } else {
                releaseOutgoingPage(outgoingPage, from: webView, capturingState: true)
            }
        }
        activePage = nil
        activeCustomURL = customURL
        webContentRecoveryState = .ready
        revealTopControls()
        guard panelIsVisible, state != .suspended else {
            if !panelIsVisible {
                snapshotStore.preload(pageID: customURL.id)
                if webView != nil {
                    suspendWebViewIfNeeded()
                }
            }
            return
        }
        load(customURL.canonicalURL, pageID: customURL.id)
    }

    func reloadCustomPinnedURL(_ url: CustomPinnedURL) {
        reloadCustomPinnedURL(url, force: false)
    }

    func reloadCustomPinnedURL(_ url: CustomPinnedURL, force: Bool) {
        if !force,
           activeCustomURL?.id == url.id,
           interceptOfflineReloadIfNeeded()
        {
            return
        }
        offlineReloadConfirmationPending = false
        cancelPendingSPANavigation(outcome: .cancelled)
        reusableForSPANavigation = false
        browserLogin.cancel()
        invalidateEditorSelection()
        activePage = nil
        activeCustomURL = url
        webContentRecoveryState = .ready
        revealTopControls()
        load(url.canonicalURL, pageID: url.id)
    }

    func panelDidShow() {
        let wasHidden = !panelIsVisible
        let retainedWebView = webView
        let retainedPageID = loadedPageID
        let warmResumeSignposter = performanceSignposter
        let measuresWarmResume = wasHidden
            && retainedWebView != nil
            && retainedPageID != nil
            && retainedPageID == activePage?.pageID
        let warmResumeToken = measuresWarmResume
            ? warmResumeSignposter?.begin(.hiddenPanelWarmResume)
            : nil
        captureTimeout = nil
        selectionCaptureGeneration &+= 1
        let resumeCommand = lifecycleController.panelDidShow(
            hasWebView: webView != nil,
            hasActivePage: activePage != nil || activeCustomURL != nil
        )
        if let deferredPageID = deferredRendererRecoveryPageID,
           let target = activeRecoveryTarget,
           target.id == deferredPageID,
           let webView
        {
            reloadAfterRendererTermination(webView, target: target)
        } else if pendingReconnectReload, !isNetworkOffline {
            pendingReconnectReload = false
            reloadAfterReconnect()
        } else if resumeCommand == .loadActivePage, let activeCustomURL {
            load(activeCustomURL.canonicalURL, pageID: activeCustomURL.id)
        } else if resumeCommand == .loadActivePage, let activePage {
            restoreOrLoad(page: activePage)
        } else if let activeCustomURL,
                  webView != nil,
                  loadedPageID != activeCustomURL.id
        {
            load(activeCustomURL.canonicalURL, pageID: activeCustomURL.id)
        } else if let activePage,
                  webView != nil,
                  loadedPageID != activePage.pageID
        {
            // A page selected while hidden reuses the retained view, so it gets
            // the same interaction-state or durable restoration as a visible switch.
            restoreOrLoad(page: activePage)
        }
        if state == .loading,
           coldWakeSnapshotImage == nil,
           let targetID = activeCustomURL?.id ?? activePage?.pageID,
           loadedPageID == targetID
        {
            setColdWakeSnapshotImage(snapshotStore.image(for: targetID))
        }
        if wasHidden,
           let retainedWebView,
           webView === retainedWebView,
           retainedPageID == activePage?.pageID
        {
            restoreSelectionAfterAttachment(
                in: retainedWebView,
                pageID: retainedPageID
            )
        }
        let generation = attachmentGeneration
        if let warmResumeToken {
            scheduleAfterAttachment { [weak self] in
                let current = self?.attachmentGeneration == generation
                warmResumeSignposter?.end(warmResumeToken, outcome: current ? .success : .cancelled)
            }
        }
        if shortcutPresentationMeasurement?.retention == .warm {
            switch state {
            case .active, .suspended:
                let token = shortcutPresentationMeasurement?.token
                scheduleAfterAttachment { [weak self] in
                    guard let self, self.attachmentGeneration == generation,
                          self.shortcutPresentationMeasurement?.token == token else { return }
                    self.finishShortcutPresentationMeasurement(outcome: .success)
                }
            case .offline, .failed:
                finishShortcutPresentationMeasurement(outcome: .failure)
            case .unloaded, .loading:
                break
            }
        }
    }

    func panelDidHide() {
        guard panelIsVisible else { return }
        attachmentGeneration &+= 1
        popupCoordinator.close()
        finishShortcutPresentationMeasurement(outcome: .cancelled)
        captureActivePageSnapshotIfReady()
        clearColdWakeSnapshot()
        lifecycleController.panelDidHide()
        captureSelectionAndSuspendIfNeeded()
    }

    /// Pre-warms an evicted `WKWebView` while the panel is still stashed (for
    /// example after launch or on stash-handle hover/pull intent) so the first
    /// reveal does not pay cold-boot latency.
    func prewarmIfEvicted() {
        guard !panelIsVisible, webView == nil, !isNetworkOffline else { return }
        if let activeCustomURL {
            load(activeCustomURL.canonicalURL, pageID: activeCustomURL.id)
            suspendWebViewIfNeeded()
        } else if let activePage {
            restoreOrLoad(page: activePage)
            suspendWebViewIfNeeded()
        }
    }

    /// Captures the active page's last URL and scroll position so a quit doesn't lose them.
    ///
    /// Page switches and evictions already capture this. Quitting does neither, so the app
    /// calls this while terminating and saves the result.
    func captureActivePageRestoration() -> DurablePageRestoration? {
        guard let webView,
              activeCustomURL == nil,
              let activePage,
              loadedPageID == activePage.pageID,
              webContentRecoveryState == .ready
        else {
            return nil
        }
        return pageStateRestoration.capture(
            page: activePage,
            currentURL: webView.url,
            interactionState: nil
        )
    }

    /// Captures the active page bitmap snapshot and flushes queued disk writes
    /// before termination, bounded by `timeout` so a stalled renderer cannot
    /// block app quit.
    func captureActivePageSnapshotForTermination(
        timeout: Duration = .milliseconds(400)
    ) async {
        guard let webView,
              state == .active,
              webContentRecoveryState == .ready,
              let targetID = activeCustomURL?.id ?? activePage?.pageID,
              loadedPageID == targetID
        else {
            await snapshotStore.flush()
            return
        }
        snapshotCaptureGeneration &+= 1
        let generation = snapshotCaptureGeneration
        let capturedImage: NSImage? = await withCheckedContinuation { continuation in
            let gate = SnapshotTerminationGate(continuation)
            let timeoutTask = Task { @MainActor in
                try? await Task.sleep(for: timeout)
                gate.resume(with: nil)
            }
            snapshotCapturer(webView) { image in
                timeoutTask.cancel()
                gate.resume(with: image)
            }
        }
        if let capturedImage,
           snapshotCaptureGeneration == generation,
           self.webView === webView
        {
            snapshotStore.store(capturedImage, for: targetID)
        }
        await snapshotStore.flush()
    }

    func beginShortcutPresentationMeasurement(
        signposter: any PerformanceSignposting,
        token: PerformanceIntervalToken?,
        retention: WebViewRetention
    ) {
        finishShortcutPresentationMeasurement(outcome: .cancelled)
        shortcutPresentationMeasurement = (signposter, token, retention)
    }

    private func load(
        _ url: URL,
        pageID: String? = nil,
        isDurableRestoration: Bool = false
    ) {
        cancelPendingSPANavigation(outcome: .cancelled)
        reusableForSPANavigation = false
        offlineSnapshot = nil
        offlineReloadConfirmationPending = false
        pendingReconnectReload = false
        invalidateEditorSelection()
        pageStateRestoration.recordLoad(
            url: url,
            pageID: pageID,
            isDurableRestoration: isDurableRestoration
        )
        let isColdWake = webView == nil
        lifecycleController.setState(.loading)
        if isColdWake, panelIsVisible, let pageID {
            setColdWakeSnapshotImage(snapshotStore.image(for: pageID))
        } else {
            clearColdWakeSnapshot()
        }
        let webView = ensureWebView()
        webContentRecoveryState = .ready
        deferredRendererRecoveryPageID = nil
        loadedPageID = pageID
        loadedRequestURL = url
        clearDetachedPageIfReturning(to: pageID)
        if let activeSlot {
            activeSlot.page = activePage
            activeSlot.loadedPageID = pageID
            activeSlot.loadedRequestURL = url
            activeSlot.webContentRecoveryState = .ready
            activeSlot.deferredRendererRecoveryPageID = nil
            activeSlot.sessionState = .loading
        }
        beginNavigationRequestMeasurement()
        applyStoredZoom(to: webView)
        loadRequest(webView, makeURLRequest(for: url))
    }

    private func makeURLRequest(for url: URL) -> URLRequest {
        if isNetworkOffline {
            return URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad)
        }
        return URLRequest(url: url)
    }

    func createNewPage() {
        if isNetworkOffline, let onOfflineNewPageRequested {
            onOfflineNewPageRequested()
            return
        }
        guard !isCreatingNewPage else { return }
        cancelPendingSPANavigation(outcome: .cancelled)
        reusableForSPANavigation = false
        activeCustomURL = nil
        isCreatingNewPage = true
        revealTopControls()
        load(Self.newPageURL, pageID: loadedPageID ?? activePage?.pageID)
    }

    func presentCommandPalette() {
        guard let webView else { return }
        focusWebView(webView)
        commandPaletteShortcutSender(webView)
    }

    static func sendCommandPaletteShortcut(to webView: WKWebView) {
        let windowNumber = webView.window?.windowNumber ?? 0
        let timestamp = ProcessInfo.processInfo.systemUptime
        func keyEvent(type: NSEvent.EventType) -> NSEvent? {
            NSEvent.keyEvent(
                with: type,
                location: .zero,
                modifierFlags: .command,
                timestamp: timestamp,
                windowNumber: windowNumber,
                context: nil,
                characters: "k",
                charactersIgnoringModifiers: "k",
                isARepeat: false,
                keyCode: UInt16(kVK_ANSI_K)
            )
        }
        if let keyDown = keyEvent(type: .keyDown),
            !webView.performKeyEquivalent(with: keyDown)
        {
            webView.keyDown(with: keyDown)
        }
        if let keyUp = keyEvent(type: .keyUp) {
            webView.keyUp(with: keyUp)
        }
    }

    func reload(force: Bool = false) {
        if !force, interceptOfflineReloadIfNeeded() {
            return
        }
        offlineReloadConfirmationPending = false
        if let activeCustomURL {
            reloadCustomPinnedURL(activeCustomURL, force: true)
            return
        }
        guard let activePage else {
            return
        }

        cancelPendingSPANavigation(outcome: .cancelled)
        reusableForSPANavigation = false
        browserLogin.cancel()
        invalidateEditorSelection()
        webContentRecoveryState = .ready
        revealTopControls()
        guard panelIsVisible else {
            suspendWebViewIfNeeded()
            return
        }
        if let webView {
            lifecycleController.setState(.loading)
            activeSlot?.sessionState = .loading
            beginNavigationRequestMeasurement()
            webView.reload()
        } else {
            restoreOrLoad(page: activePage)
        }
    }

    func confirmOfflineReload() {
        offlineReloadConfirmationPending = false
        if let activeCustomURL {
            reloadCustomPinnedURL(activeCustomURL, force: true)
        } else if let activePage {
            reloadPinnedPage(activePage, force: true)
        }
    }

    func dismissOfflineReloadConfirmation() {
        offlineReloadConfirmationPending = false
    }

    /// Prevents an accidental reload from wiping a live, loaded page (and any
    /// unsynced edits) while the laptop is offline. Returns `true` if the reload
    /// was intercepted and the user should be asked before proceeding.
    private func interceptOfflineReloadIfNeeded() -> Bool {
        guard isNetworkOffline,
              state == .active,
              webView != nil,
              webContentRecoveryState == .ready
        else {
            return false
        }
        offlineReloadConfirmationPending = true
        return true
    }

    func handlePageConnectivity(
        _ connectivityState: NotionPageConnectivityState,
        from webView: WKWebView?,
        generation: UInt
    ) {
        guard let webView, isCurrent(webView, generation: generation) else {
            return
        }
        pageReportedOffline = connectivityState == .offline
        syncEffectiveOfflineState()
    }

    private func handleConnectivityStatusChange(_ status: NetworkConnectivityStatus) {
        lifecycleController.setOffline(status.isOffline)
        if status == .online {
            pageReportedOffline = false
            offlineReloadConfirmationPending = false
            retireOfflineInactiveSlots()
            let effectiveState = state == .suspended
                ? (activeSlot?.sessionState ?? state)
                : state
            if effectiveState == .offline {
                if panelIsVisible {
                    pendingReconnectReload = false
                    reloadAfterReconnect()
                } else {
                    pendingReconnectReload = true
                }
            }
        }
        syncEffectiveOfflineState()
    }

    private func syncEffectiveOfflineState() {
        let offline = connectivityMonitor.status.isOffline || pageReportedOffline
        if isNetworkOffline != offline {
            isNetworkOffline = offline
        }
        if !offline {
            offlineReloadConfirmationPending = false
        }
    }

    private func retireOfflineInactiveSlots() {
        let offlineInactive = pooledSlots.filter {
            $0 !== activeSlot && $0.sessionState == .offline
        }
        for slot in offlineInactive {
            retireSlot(slot)
        }
    }

    private func reloadAfterReconnect() {
        if let activeCustomURL {
            load(activeCustomURL.canonicalURL, pageID: activeCustomURL.id)
        } else if let activePage {
            restoreOrLoad(page: activePage)
        }
    }

    func openInBrowser() {
        if let customURL = activeCustomURL {
            openURL(webView?.url ?? customURL.canonicalURL)
            return
        }
        guard let activePage else {
            return
        }

        openURL(activePage.canonicalURL)
    }

    func continueLoginInBrowser() {
        browserLogin.start()
    }

    func performBrowserLoginAction() {
        browserLogin.performAction()
    }

    func browserLoginRouteDidChange(to url: URL?) {
        browserLogin.routeDidChange(to: url)
    }

    func finishBrowserLoginRestorationIfNeeded(at url: URL?) {
        browserLogin.finishRestoration(at: url)
    }

    func handleEditorActivity(_ activity: NotionEditorActivity) {
        let isTyping = activity == .typingStarted
        guard isTypingInPage != isTyping else { return }
        isTypingInPage = isTyping
        lifecycleController.setEvictionProtected(isTyping)
    }

    func handleScrollSnapshot(_ snapshot: NotionScrollSnapshot) {
        pageStateRestoration.recordScroll(snapshot, pageID: loadedPageID)
    }

    func handleScrollSnapshot(
        _ snapshot: NotionScrollSnapshot,
        from webView: WKWebView?,
        generation: UInt
    ) {
        guard let webView, isCurrent(webView, generation: generation) else {
            return
        }
        handleScrollSnapshot(snapshot)
    }

    func handleUsefulContent(
        _ message: NotionUsefulContentMessage,
        from webView: WKWebView?,
        generation: UInt
    ) {
        guard let webView, isCurrent(webView, generation: generation) else {
            return
        }
        guard completedUsefulContentDocumentID != message.documentID else { return }
        let measurementGeneration = usefulContentMeasurementGeneration
        usefulContentDocumentIdentifierReader(webView) { [weak self, weak webView] documentID in
            guard let self,
                  let webView,
                  self.isCurrent(webView, generation: generation),
                  self.usefulContentMeasurementGeneration == measurementGeneration,
                  self.completedUsefulContentDocumentID != message.documentID,
                  documentID == message.documentID
            else {
                return
            }
            self.processUsefulContentMessage(message, from: webView)
        }
    }

    private func processUsefulContentMessage(
        _ message: NotionUsefulContentMessage,
        from webView: WKWebView
    ) {
        guard completedUsefulContentDocumentID != message.documentID else { return }
        switch message.state {
        case .ready:
            guard finishedNavigationMatchesLoadedPage(
                at: webView.url ?? loadedRequestURL
            ) else {
                pendingUsefulContentMessage = message
                return
            }
            completedUsefulContentDocumentID = message.documentID
            clearColdWakeSnapshot()
            finishUsefulContentMeasurements(outcome: .success)
        case .timedOut:
            completedUsefulContentDocumentID = message.documentID
            clearColdWakeSnapshot()
            finishUsefulContentMeasurements(outcome: .failure)
        }
    }

    private func retryPendingUsefulContentMessage() {
        guard let webView, let message = pendingUsefulContentMessage else { return }
        processUsefulContentMessage(message, from: webView)
    }

    private func invalidateUsefulContentDocumentTracking() {
        usefulContentMeasurementGeneration &+= 1
        pendingUsefulContentMessage = nil
    }

    func handleSPANavigation(
        _ message: NotionSPANavigationMessage,
        from webView: WKWebView?,
        generation: UInt
    ) {
        guard let webView,
              isCurrent(webView, generation: generation),
              let pending = pendingSPANavigation,
              pending.webView === webView,
              pending.requestID == message.requestID,
              pending.targetPage.pageID == message.targetPageID
        else {
            return
        }

        switch message.state {
        case .ready:
            completePendingSPANavigation(pending, webView: webView)
        case .fallback:
            fallbackFromPendingSPANavigation(requestID: pending.requestID)
        }
    }

    private func completePendingSPANavigation(
        _ pending: PendingSPANavigation,
        webView: WKWebView
    ) {
        pendingSPANavigation?.timeout = nil
        pendingSPANavigation = nil
        detachedPageID = nil
        pageStateRestoration.navigationDidFinish()
        clearColdWakeSnapshot()
        activeSlot?.sessionState = .active
        activeSlot?.page = pending.targetPage
        publishNavigationState(.active)
        if let token = spaSwitchToken {
            performanceSignposter?.end(token, outcome: .success)
            spaSwitchToken = nil
        }
        if let token = restorationToken {
            performanceSignposter?.end(token, outcome: .success)
            restorationToken = nil
        }
        finishShortcutPresentationMeasurement(outcome: .success)
        if !panelIsVisible {
            suspendWebViewIfNeeded()
        }
        adoptResolvedPage(
            at: webView.url,
            from: webView,
            generation: pending.generation,
            documentTitle: webView.title
        )
        applyStoredZoom(to: webView)
        applyCompactPiPStyleIfNeeded(to: webView)
        let scrollRestoration =
            pageStateRestoration.takePendingScrollRestoration(for: pending.targetPage.pageID)
            ?? pageStateRestoration.durableRestoration(for: pending.targetPage.pageID)
        if let scrollRestoration {
            scrollRestorer(webView, scrollRestoration)
        }
    }

    private func fallbackFromPendingSPANavigation(requestID: UUID) {
        guard let pending = pendingSPANavigation,
              pending.requestID == requestID
        else {
            return
        }
        pendingSPANavigation?.timeout = nil
        pendingSPANavigation = nil
        if let token = spaSwitchToken {
            performanceSignposter?.end(token, outcome: .failure)
            spaSwitchToken = nil
        }
        guard activeSlot?.webView === pending.webView,
              activePage?.pageID == pending.targetPage.pageID
        else {
            return
        }
        executeRestorationPlan(pending.fallbackPlan, for: pending.targetPage)
    }

    private func cancelPendingSPANavigation(outcome: PerformanceOutcome) {
        guard let pending = pendingSPANavigation else { return }
        pending.timeout?.cancel()
        pendingSPANavigation = nil
        if let token = spaSwitchToken {
            performanceSignposter?.end(token, outcome: outcome)
            spaSwitchToken = nil
        }
    }

    func evictInteractionSnapshots(retaining pageIDs: Set<String>) {
        pageStateRestoration.evictInteractionStates(retaining: pageIDs)
        var retainedSnapshotIDs = pageIDs
        if let activePageID = activePage?.pageID {
            retainedSnapshotIDs.insert(activePageID)
        }
        if let activeCustomURLID = activeCustomURL?.id {
            retainedSnapshotIDs.insert(activeCustomURLID)
        }
        snapshotStore.prune(retaining: retainedSnapshotIDs)
    }

    func handleEditorActivity(
        _ activity: NotionEditorActivity,
        from webView: WKWebView?
    ) {
        handleEditorActivity(
            activity,
            from: webView,
            generation: currentBridgeGeneration
        )
    }

    func handleEditorActivity(
        _ activity: NotionEditorActivity,
        from webView: WKWebView?,
        generation: UInt
    ) {
        guard let webView, isCurrent(webView, generation: generation) else {
            return
        }
        handleEditorActivity(activity)
    }

    func revealTopControls() {
        handleEditorActivity(.editingEnded)
    }

    func handleMemoryPressure(_ level: NotionMemoryPressureLevel) {
        #if PERCH_DEVELOPER
        DeveloperDiagnosticsLog.shared.recordMemoryPressure(level)
        #endif
        switch level {
        case .warning:
            // Evict non-active hot pool slots first so memory pressure is
            // relieved before touching the active page.
            if evictAllInactiveSlots() > 0 {
                return
            }
            // A hidden panel gives its renderer back unless someone is still typing in it.
            // Check typing first: suspending clears the typing flag.
            guard !panelIsVisible, webView != nil, !isTypingInPage else { return }
            suspendWebViewIfNeeded()
            lifecycleController.requestEvictionIfEligible()
        case .critical:
            _ = evictAllInactiveSlots()
            if !panelIsVisible, webView != nil {
                suspendWebViewIfNeeded()
            }
            if lifecycleController.requestEvictionIfEligible(ignoringProtection: true) {
                pageStateRestoration.removeAllInteractionStates()
            }
        }
    }

    func evictWarmWebView() {
        _ = lifecycleController.requestEvictionIfEligible()
    }

    private func tearDownEvictedWebView() {
        let evictedInactiveCount = evictAllInactiveSlots()
        guard let webView else {
            if evictedInactiveCount > 0 {
                lifecycleController.didEvictWebView()
            }
            return
        }
        let evictionToken = performanceSignposter?.begin(.webViewEviction)

        if let activePage {
            captureAndTearDown(webView, page: activePage)
        } else {
            _ = retire(webView)
        }
        lifecycleController.didEvictWebView()
        performanceSignposter?.end(
            evictionToken,
            outcome: .success,
            metadata: PerformanceMetadata(
                cacheEntryCount: pageStateRestoration.interactionStateCount
            )
        )
    }

    private func isHotPoolEligible(pageID: String) -> Bool {
        hotWebViewPoolCapacity > 1
            && hotPoolEligiblePageIDs.contains(workingSetPolicy.canonicalID(pageID))
    }

    private func hotPoolSlot(for pageID: String) -> WebViewSlot? {
        let canonical = workingSetPolicy.canonicalID(pageID)
        return pooledSlots.first { slot in
            guard let slotPageID = slot.loadedPageID else { return false }
            return workingSetPolicy.canonicalID(slotPageID) == canonical
                && slot.webContentRecoveryState == .ready
                && slot.deferredRendererRecoveryPageID == nil
        }
    }

    private func shouldParkActiveSlot(for outgoingPage: NotionPageReference) -> Bool {
        guard let activeSlot,
              activeSlot.webView === webView,
              loadedPageID == outgoingPage.pageID,
              webContentRecoveryState == .ready,
              (isHotPoolEligible(pageID: outgoingPage.pageID)
                || (isNetworkOffline && hotWebViewPoolCapacity > 1))
        else {
            return false
        }
        let effectiveState = state == .suspended ? activeSlot.sessionState : state
        return effectiveState == .active
    }

    private func parkActiveSlot(_ outgoingPage: NotionPageReference) {
        guard let activeSlot else { return }
        let effectiveState = state == .suspended ? activeSlot.sessionState : state
        // Preserve durable URL/scroll restoration without overwriting interactionState
        // or detaching the live WebView from its document.
        endEditing(activeSlot.webView)
        pauseMedia(activeSlot.webView)
        if loadedPageID == outgoingPage.pageID,
           let restoration = pageStateRestoration.capture(
               page: outgoingPage,
               currentURL: activeSlot.webView.url,
               interactionState: nil
           )
        {
            onRestorationCaptured?(restoration)
        }
        finishNavigationRequestMeasurement(outcome: .cancelled)
        finishUsefulContentMeasurements(outcome: .cancelled)
        cancelRestorationMeasurement()
        popupCoordinator.close()
        activeSlot.lastAccessedOrder = nextPoolAccessOrder()
        saveActiveSlotState(page: outgoingPage, sessionState: effectiveState)
        self.activeSlot = nil
        webView = nil
        loadedPageID = nil
        loadedRequestURL = nil
        detachedPageID = nil
        deferredRendererRecoveryPageID = nil
        reusableForSPANavigation = false
    }

    private func prepareSlotForPoolMiss() {
        guard pooledSlots.count >= hotWebViewPoolCapacity,
              let lruSlot = inactiveSlotsInLRUOrder().first
        else {
            return
        }
        activateSlot(lruSlot)
        if let lruPage = lruSlot.page {
            releaseOutgoingPage(lruPage, from: lruSlot.webView, capturingState: true)
        } else {
            retireSlot(lruSlot)
        }
    }

    private func inactiveSlotsInLRUOrder() -> [WebViewSlot] {
        pooledSlots
            .filter { $0 !== activeSlot }
            .sorted { $0.lastAccessedOrder < $1.lastAccessedOrder }
    }

    @discardableResult
    private func evictLeastRecentlyUsedInactiveSlot() -> Bool {
        let inactiveSlots = inactiveSlotsInLRUOrder()
        guard !inactiveSlots.isEmpty else { return false }
        let preferredPageID = workingSetPolicy.nextEvictableHotWebViewID(
            from: inactiveSlots.compactMap(\.loadedPageID),
            activePageID: activePage?.pageID
        )
        let targetSlot = preferredPageID.flatMap { pageID in
            inactiveSlots.first { slot in
                slot.loadedPageID.map(workingSetPolicy.canonicalID) == workingSetPolicy.canonicalID(pageID)
            }
        } ?? inactiveSlots[0]
        evictInactiveSlot(targetSlot)
        return true
    }

    @discardableResult
    private func evictAllInactiveSlots() -> Int {
        let inactiveSlots = inactiveSlotsInLRUOrder()
        for slot in inactiveSlots {
            evictInactiveSlot(slot)
        }
        return inactiveSlots.count
    }

    private func evictInactiveSlot(_ slot: WebViewSlot) {
        let evictionToken = performanceSignposter?.begin(.webViewEviction)
        if let page = slot.page,
           slot.webContentRecoveryState == .ready,
           slot.loadedPageID == page.pageID
        {
            endEditing(slot.webView)
            if let restoration = pageStateRestoration.capture(
                page: page,
                currentURL: slot.webView.url,
                interactionState: interactionStateReader(slot.webView)
            ) {
                onRestorationCaptured?(restoration)
            }
        }
        retireSlot(slot)
        performanceSignposter?.end(
            evictionToken,
            outcome: .success,
            metadata: PerformanceMetadata(
                cacheEntryCount: pageStateRestoration.interactionStateCount
            )
        )
    }

    private func retireSlot(_ slot: WebViewSlot) {
        let webView = slot.webView
        let wasActive = activeSlot === slot
        if wasActive {
            cancelPendingSPANavigation(outcome: .cancelled)
            reusableForSPANavigation = false
            finishNavigationRequestMeasurement(outcome: .cancelled)
            finishUsefulContentMeasurements(outcome: .cancelled)
            cancelRestorationMeasurement()
            browserLogin.cancel()
            popupCoordinator.close()
            clearColdWakeSnapshot()
            lifecycleController.cancelIdleEviction()
            activeSlot = nil
            self.webView = nil
            loadedPageID = nil
            loadedRequestURL = nil
            deferredRendererRecoveryPageID = nil
            detachedPageID = nil
        }
        if let urlObservation = slot.urlObservation {
            invalidateURLObservation(urlObservation)
            slot.urlObservation = nil
        }
        slot.titleObservation?.invalidate()
        slot.titleObservation = nil
        slot.scriptMessageCoordinator.remove(from: webView.configuration.userContentController)
        (webView as? ExternalDropActivatingWebView)?.onReloadRequested = nil
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        stopLoading(webView)
        webView.removeFromSuperview()
        pooledSlots.removeAll { $0 === slot }
        syncPublishedPooledWebViews()
    }

    @discardableResult
    private func retire(_ webView: WKWebView) -> Bool {
        guard let slot = activeSlot, slot.webView === webView else {
            return false
        }
        retireSlot(slot)
        return true
    }

    private func isCurrent(_ webView: WKWebView, generation: UInt? = nil) -> Bool {
        guard let activeSlot, activeSlot.webView === webView else {
            return false
        }
        return generation == nil || generation == activeSlot.scriptMessageCoordinator.generation
    }

    private func captureSelectionAndSuspendIfNeeded() {
        invalidateEditorSelection()
        let generation = selectionCaptureGeneration
        guard let webView,
              state == .active,
              let pageID = activePage?.pageID,
              loadedPageID == pageID,
              Self.isTrustedSelectionContext(webView, pageID: pageID)
        else {
            suspendWebViewIfNeeded()
            return
        }

        // A stalled renderer must not keep a hidden editor attached indefinitely.
        captureTimeout = scheduleCaptureTimeout(0.5) { [weak self, weak webView] in
            guard let self, let webView, self.webView === webView,
                  self.selectionCaptureGeneration == generation,
                  self.captureTimeout != nil, !self.panelIsVisible else { return }
            self.invalidateEditorSelectionAndSuspendIfHidden()
        }
        selectionEvaluator(webView, .capture) { [weak self, weak webView] result in
            guard let self,
                  let webView,
                  self.selectionCaptureGeneration == generation,
                  !self.panelIsVisible,
                  self.webView === webView,
                  self.activePage?.pageID == pageID,
                  self.loadedPageID == pageID
            else {
                return
            }

            self.captureTimeout = nil
            if case let .success(value) = result,
               let snapshot = NotionEditorSelectionSnapshot(javaScriptValue: value)
            {
                self.savedEditorSelection = (pageID, snapshot)
            }
            self.suspendWebViewIfNeeded()
        }
    }

    private func invalidateEditorSelection() {
        captureTimeout = nil
        selectionCaptureGeneration &+= 1
        savedEditorSelection = nil
    }

    private func invalidateEditorSelectionAndSuspendIfHidden() {
        invalidateEditorSelection()
        if !panelIsVisible {
            suspendWebViewIfNeeded()
        }
    }

    private func suspendWebViewIfNeeded() {
        guard let webView,
              lifecycleController.suspend(hasWebView: true)
        else {
            revealTopControls()
            return
        }

        revealTopControls()
        endEditing(webView)
        pauseMedia(webView)
    }

    private func setColdWakeSnapshotImage(_ image: NSImage?) {
        coldWakeSnapshotGeneration &+= 1
        coldWakeSnapshotFallbackTimer = nil
        if coldWakeSnapshotImage !== image {
            coldWakeSnapshotImage = image
        }
    }

    private func clearColdWakeSnapshot() {
        coldWakeSnapshotGeneration &+= 1
        coldWakeSnapshotFallbackTimer = nil
        if coldWakeSnapshotImage != nil {
            coldWakeSnapshotImage = nil
        }
    }

    private func scheduleColdWakeSnapshotFallbackIfNeeded() {
        guard coldWakeSnapshotImage != nil else { return }
        coldWakeSnapshotGeneration &+= 1
        let generation = coldWakeSnapshotGeneration
        coldWakeSnapshotFallbackTimer = scheduleColdWakeSnapshotFallback(
            coldWakeSnapshotFallbackDelay
        ) { [weak self] in
            guard let self, self.coldWakeSnapshotGeneration == generation else { return }
            self.clearColdWakeSnapshot()
        }
    }

    private func captureActivePageSnapshotIfReady() {
        guard let webView,
              state == .active,
              webContentRecoveryState == .ready,
              let targetID = activeCustomURL?.id ?? activePage?.pageID,
              loadedPageID == targetID
        else {
            return
        }
        snapshotCaptureGeneration &+= 1
        let generation = snapshotCaptureGeneration
        snapshotCapturer(webView) { [weak self, weak webView] image in
            guard let self,
                  let webView,
                  let image,
                  self.snapshotCaptureGeneration == generation,
                  self.webView === webView
            else {
                return
            }
            self.snapshotStore.store(image, for: targetID)
        }
    }

    private func restoreSelectionAfterAttachment(in webView: WKWebView, pageID: String?) {
        guard let pageID else { return }
        let generation = attachmentGeneration
        scheduleAfterAttachment { [weak self, weak webView] in
            guard let self,
                  self.attachmentGeneration == generation,
                  let webView,
                  self.panelIsVisible,
                  self.webView === webView,
                  self.activePage?.pageID == pageID,
                  self.loadedPageID == pageID
            else {
                return
            }

            self.focusWebView(webView)
            let savedSelection = self.savedEditorSelection
            self.savedEditorSelection = nil
            guard savedSelection?.pageID == pageID,
                  let snapshot = savedSelection?.snapshot,
                  Self.isTrustedSelectionContext(webView, pageID: pageID)
            else {
                return
            }
            self.selectionEvaluator(webView, .restore(snapshot)) { _ in }
        }
    }

    private static func isTrustedSelectionContext(_ webView: WKWebView, pageID: String) -> Bool {
        guard WebNavigationDestination.classify(webView.url) == .trustedNotion,
              let url = webView.url,
              let page = try? NotionPageReference(validating: url)
        else {
            return false
        }
        return page.pageID == pageID
    }

    private func cancelRestorationMeasurement() {
        guard let token = restorationToken else { return }
        restorationToken = nil
        performanceSignposter?.end(token, outcome: .cancelled)
    }

    private func restoreOrLoad(page: NotionPageReference) {
        invalidateEditorSelection()
        cancelPendingSPANavigation(outcome: .cancelled)
        cancelRestorationMeasurement()
        restorationToken = performanceSignposter?.begin(.notionSessionRestoration)
        let plan = pageStateRestoration.restorationPlan(for: page)
        if attemptSPANavigationIfEligible(for: page, fallbackPlan: plan) {
            return
        }
        reusableForSPANavigation = false
        executeRestorationPlan(plan, for: page)
    }

    private func attemptSPANavigationIfEligible(
        for page: NotionPageReference,
        fallbackPlan: NotionPageStateRestorationCoordinator.RestorationPlan
    ) -> Bool {
        guard reusableForSPANavigation,
              let slot = activeSlot
        else {
            return false
        }
        let targetURL: URL
        switch fallbackPlan {
        case let .load(url, _):
            targetURL = url
        case .interactionState:
            targetURL = pageStateRestoration.durableRestoration(for: page.pageID)?.lastURL
                ?? page.canonicalURL
        }
        guard NotionSPANavigationBridge.canRouteInPlace(from: slot.webView.url, to: targetURL) else {
            return false
        }

        reusableForSPANavigation = false
        let requestID = UUID()
        let request = NotionSPANavigationRequest(
            requestID: requestID,
            targetPageID: page.pageID,
            targetURL: targetURL,
            targetRelativePath: NotionSPANavigationBridge.targetRelativePath(
                for: targetURL,
                pageID: page.pageID
            ),
            targetHyphenatedID: NotionSPANavigationBridge.hyphenatedPageID(page.pageID)
        )
        let generation = slot.scriptMessageCoordinator.generation
        loadedPageID = page.pageID
        loadedRequestURL = targetURL
        slot.page = page
        slot.loadedPageID = page.pageID
        slot.loadedRequestURL = targetURL
        clearDetachedPageIfReturning(to: page.pageID)
        clearColdWakeSnapshot()
        lifecycleController.setState(.loading)
        slot.sessionState = .loading
        spaSwitchToken = performanceSignposter?.begin(.spaPageSwitch)

        let activeSPATimeout = isNetworkOffline
            ? offlineSPANavigationTimeout
            : spaNavigationTimeout
        let timeout = scheduleSPANavigationTimeout(activeSPATimeout) { [weak self] in
            self?.fallbackFromPendingSPANavigation(requestID: requestID)
        }
        pendingSPANavigation = PendingSPANavigation(
            requestID: requestID,
            targetPage: page,
            fallbackPlan: fallbackPlan,
            webView: slot.webView,
            generation: generation,
            timeout: timeout
        )
        spaNavigator(slot.webView, request) { [weak self] dispatched in
            guard let self, !dispatched else { return }
            self.fallbackFromPendingSPANavigation(requestID: requestID)
        }
        return true
    }

    private func executeRestorationPlan(
        _ plan: NotionPageStateRestorationCoordinator.RestorationPlan,
        for page: NotionPageReference
    ) {
        switch plan {
        case let .interactionState(interactionState):
            let isColdWake = webView == nil
            let webView = ensureWebView()
            finishNavigationUsefulContentMeasurements(outcome: .cancelled)
            interactionStateRestoreToUsefulContentToken = performanceSignposter?.begin(
                .interactionStateRestoreToUsefulContent
            )
            if isColdWake, panelIsVisible {
                setColdWakeSnapshotImage(snapshotStore.image(for: page.pageID))
            } else {
                clearColdWakeSnapshot()
            }
            interactionStateWriter(webView, interactionState)
            loadedPageID = page.pageID
            clearDetachedPageIfReturning(to: page.pageID)
            applyStoredZoom(to: webView)
            lifecycleController.setState(.loading)
            if let activeSlot {
                activeSlot.page = page
                activeSlot.loadedPageID = page.pageID
                activeSlot.sessionState = .loading
            }
        case let .load(restorationURL, isDurableRestoration):
            load(
                restorationURL,
                pageID: page.pageID,
                isDurableRestoration: isDurableRestoration
            )
        }
    }

    private func beginNavigationRequestMeasurement(
        preservingUsefulContentContext: Bool = false
    ) {
        invalidateUsefulContentDocumentTracking()
        finishNavigationRequestMeasurement(outcome: .cancelled)
        if preservingUsefulContentContext {
            if commitToUsefulContentToken != nil {
                performanceSignposter?.end(commitToUsefulContentToken, outcome: .cancelled)
                commitToUsefulContentToken = nil
            }
        } else {
            finishNavigationUsefulContentMeasurements(outcome: .cancelled)
        }
        navigationRequestToCommitToken = performanceSignposter?.begin(
            .navigationRequestToCommit
        )
    }

    private func finishNavigationRequestMeasurement(outcome: PerformanceOutcome) {
        guard navigationRequestToCommitToken != nil else { return }
        performanceSignposter?.end(navigationRequestToCommitToken, outcome: outcome)
        navigationRequestToCommitToken = nil
    }

    private func finishNavigationUsefulContentMeasurements(
        outcome: PerformanceOutcome
    ) {
        if commitToUsefulContentToken != nil {
            performanceSignposter?.end(commitToUsefulContentToken, outcome: outcome)
            commitToUsefulContentToken = nil
        }
        if interactionStateRestoreToUsefulContentToken != nil {
            performanceSignposter?.end(
                interactionStateRestoreToUsefulContentToken,
                outcome: outcome
            )
            interactionStateRestoreToUsefulContentToken = nil
        }
        if rendererRecoveryToUsefulContentToken != nil {
            performanceSignposter?.end(
                rendererRecoveryToUsefulContentToken,
                outcome: outcome
            )
            rendererRecoveryToUsefulContentToken = nil
        }
    }

    private func finishUsefulContentMeasurements(outcome: PerformanceOutcome) {
        finishNavigationUsefulContentMeasurements(outcome: outcome)
        finishShortcutPresentationMeasurement(outcome: outcome)
        invalidateUsefulContentDocumentTracking()
    }

    /// Captures the page's state and destroys the view. Only eviction uses this;
    /// page switches keep the view through `releaseOutgoingPage`.
    private func captureAndTearDown(
        _ webView: WKWebView,
        page: NotionPageReference
    ) {
        guard isCurrent(webView) else { return }
        if webContentRecoveryState == .ready {
            captureState(of: webView, for: page)
        }
        _ = retire(webView)
    }

    /// Frees the live view from the outgoing page so the next page or custom URL
    /// navigates the same `WKWebView`. Keeping the view keeps its WebContent
    /// process, caches, and storage warm instead of booting Notion from scratch.
    /// A view whose renderer is still recovering is retired instead, because its
    /// state can't be trusted.
    private func releaseOutgoingPage(
        _ page: NotionPageReference,
        from webView: WKWebView,
        capturingState: Bool
    ) {
        guard isCurrent(webView) else { return }
        guard webContentRecoveryState == .ready else {
            reusableForSPANavigation = false
            _ = retire(webView)
            return
        }
        let effectiveState = state == .suspended
            ? (activeSlot?.sessionState ?? state)
            : state
        reusableForSPANavigation = capturingState && effectiveState == .active
        if capturingState {
            captureState(of: webView, for: page)
        }
        finishNavigationRequestMeasurement(outcome: .cancelled)
        finishUsefulContentMeasurements(outcome: .cancelled)
        cancelRestorationMeasurement()
        popupCoordinator.close()
        detachedPageID = loadedPageID ?? detachedPageID
        loadedPageID = nil
        loadedRequestURL = nil
    }

    /// Loading the page the view just left is a deliberate return, so its URL
    /// may be adopted again.
    private func clearDetachedPageIfReturning(to pageID: String?) {
        if pageID != nil, pageID == detachedPageID {
            detachedPageID = nil
        }
    }

    private func captureState(of webView: WKWebView, for page: NotionPageReference) {
        endEditing(webView)
        // After a page is selected while hidden, the retained view still holds the
        // previous document. Its state must never be saved under the new page.
        guard loadedPageID == page.pageID else { return }
        if let restoration = pageStateRestoration.capture(
            page: page,
            currentURL: webView.url,
            interactionState: interactionStateReader(webView)
        ) {
            onRestorationCaptured?(restoration)
        }
    }

    private func publishNavigationState(_ navigationState: NotionWebSessionState) {
        activeSlot?.sessionState = navigationState
        lifecycleController.publishNavigationState(navigationState)
    }

    private func installMemoryPressureSource() {
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: .main
        )
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let event = self.memoryPressureSource?.data ?? []
                self.handleMemoryPressure(event.contains(.critical) ? .critical : .warning)
            }
        }
        memoryPressureSource = source
        source.resume()
    }

    private static func makeWebView() -> WKWebView {
        let configuration = WKWebViewConfiguration()
        // Share the single default persistent data store so Notion's offline
        // IndexedDB/ServiceWorker cache and session cookies are never duplicated
        // across separate non-default stores.
        configuration.websiteDataStore = WKWebsiteDataStore.default()
        configuration.preferences.inactiveSchedulingPolicy = .suspend
        NotionContentBlockerController.shared.attach(
            to: configuration.userContentController
        )
        let webView = ExternalDropActivatingWebView(frame: .zero, configuration: configuration)
        #if PERCH_DEVELOPER
        // Developer builds can be inspected from Safari's Develop menu.
        webView.isInspectable = true
        #endif
        return webView
    }
}

extension NotionWebSession: WKNavigationDelegate {
    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction
    ) async -> WKNavigationActionPolicy {
        guard isCurrent(webView) else {
            return .cancel
        }
        let context: NotionWebNavigationContext
        if let targetFrame = navigationAction.targetFrame {
            context = targetFrame.isMainFrame ? .mainFrame : .subframe
        } else {
            context = .newWindow
        }
        return navigationPolicy(
            for: navigationAction.request.url,
            context: context
        )
    }

    func navigationPolicy(
        for url: URL?,
        context: NotionWebNavigationContext
    ) -> WKNavigationActionPolicy {
        switch navigationDecisionPolicy.actionDecision(
            for: url,
            context: context,
            mode: browsingMode
        ) {
        case .allow:
            return .allow
        case .cancel:
            return .cancel
        case let .openExternally(url):
            openURL(url)
            return .cancel
        }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation _: WKNavigation!) {
        guard isCurrent(webView) else { return }
        if case .failed = webContentRecoveryState { return }
        cancelPendingSPANavigation(outcome: .cancelled)
        invalidateUsefulContentDocumentTracking()
        if navigationRequestToCommitToken == nil {
            beginNavigationRequestMeasurement(preservingUsefulContentContext: true)
        }
        revealTopControls()
        invalidateEditorSelection()
        publishNavigationState(.loading)
        if !panelIsVisible {
            suspendWebViewIfNeeded()
        }
    }

    func webView(_ webView: WKWebView, didCommit _: WKNavigation!) {
        guard isCurrent(webView) else { return }
        cancelPendingSPANavigation(outcome: .cancelled)
        if let detachedPageID {
            let committedPageID = webView.url.flatMap {
                try? NotionPageReference(validating: $0)
            }?.pageID
            if committedPageID != detachedPageID {
                self.detachedPageID = nil
            }
        }
        finishNavigationRequestMeasurement(outcome: .success)
        if commitToUsefulContentToken != nil {
            performanceSignposter?.end(commitToUsefulContentToken, outcome: .cancelled)
        }
        commitToUsefulContentToken = performanceSignposter?.begin(.commitToUsefulContent)
        applyStoredZoom(to: webView)
        applyCompactPiPStyleIfNeeded(to: webView)
    }

    func webView(_ webView: WKWebView, didFinish _: WKNavigation!) {
        guard isCurrent(webView) else { return }
        switch webContentRecoveryState {
        case let .attempting(pageID):
            guard pageID == activeRecoveryTarget?.id, pageID == loadedPageID else { return }
            webContentRecoveryState = .ready
        case .failed:
            return
        case .ready:
            break
        }
        let finishedLoadedPage = finishedNavigationMatchesLoadedPage(
            at: webView.url ?? loadedRequestURL
        )
        if finishedLoadedPage {
            pageStateRestoration.navigationDidFinish()
        }
        invalidateEditorSelection()
        if activeCustomURL != nil || !finishedLoadedPage {
            clearColdWakeSnapshot()
        } else {
            scheduleColdWakeSnapshotFallbackIfNeeded()
        }
        offlineSnapshot = nil
        offlineReloadConfirmationPending = false
        pendingReconnectReload = false
        publishNavigationState(.active)
        if restorationToken != nil {
            performanceSignposter?.end(restorationToken, outcome: .success)
        }
        restorationToken = nil
        if !panelIsVisible {
            suspendWebViewIfNeeded()
        }
        adoptResolvedPage(
            at: webView.url,
            from: webView,
            generation: currentBridgeGeneration,
            documentTitle: webView.title
        )
        applyStoredZoom(to: webView)
        applyCompactPiPStyleIfNeeded(to: webView)
        browserLoginRouteDidChange(to: webView.url)
        finishBrowserLoginRestorationIfNeeded(at: webView.url)
        retryPendingUsefulContentMessage()
        if pendingUsefulContentMessage != nil {
            finishUsefulContentMeasurements(outcome: .failure)
        }
        if finishedLoadedPage,
           let restoration = pageStateRestoration.takePendingScrollRestoration(
            for: loadedPageID
           )
        {
            scrollRestorer(webView, restoration)
        }
    }

    private func finishShortcutPresentationMeasurement(outcome: PerformanceOutcome) {
        guard let measurement = shortcutPresentationMeasurement else { return }
        shortcutPresentationMeasurement = nil
        measurement.signposter.end(
            measurement.token,
            outcome: outcome,
            metadata: PerformanceMetadata(webViewRetention: measurement.retention)
        )
    }

    func finishedNavigationMatchesLoadedPage(at url: URL?) -> Bool {
        guard let loadedPageID,
              let url,
              let page = try? NotionPageReference(validating: url)
        else {
            return false
        }
        return page.pageID == loadedPageID
    }

    func adoptResolvedPage(at url: URL?) {
        guard let webView else { return }
        adoptResolvedPage(
            at: url,
            from: webView,
            generation: currentBridgeGeneration
        )
    }

    func adoptResolvedPage(at url: URL?, from webView: WKWebView) {
        adoptResolvedPage(
            at: url,
            from: webView,
            generation: currentBridgeGeneration
        )
    }

    private func adoptResolvedPage(
        at url: URL?,
        from webView: WKWebView,
        generation: UInt,
        documentTitle: String? = nil
    ) {
        guard let url,
              isCurrent(webView, generation: generation),
              activeCustomURL == nil,
              var resolvedPage = try? NotionPageReference(validating: url),
              webView.url == url,
              loadedPageID == activePage?.pageID,
              resolvedPage.pageID != detachedPageID
        else {
            return
        }

        let previousPage = activePage
        let changesPage = resolvedPage.pageID != previousPage?.pageID
        if !changesPage {
            resolvedPage = resolvedPage.resolvingDisplayTitle(documentTitle)
            if resolvedPage.displayTitle == nil {
                resolvedPage = resolvedPage.resolvingDisplayTitle(previousPage?.displayTitle)
            }
        }
        guard resolvedPage != previousPage else { return }

        if changesPage {
            revealTopControls()
            invalidateEditorSelection()
        }
        activePage = resolvedPage
        loadedPageID = resolvedPage.pageID
        loadedRequestURL = url
        isCreatingNewPage = false
        if changesPage {
            applyStoredZoom(to: webView)
        }
        if let activeSlot {
            activeSlot.page = resolvedPage
            activeSlot.loadedPageID = resolvedPage.pageID
            activeSlot.loadedRequestURL = url
        }
        // If Notion navigated in-place onto a page that already had a parked
        // slot, retire the stale duplicate so each page owns at most one slot.
        let duplicateSlots = pooledSlots.filter { slot in
            slot !== activeSlot
                && slot.loadedPageID.map(workingSetPolicy.canonicalID)
                    == workingSetPolicy.canonicalID(resolvedPage.pageID)
        }
        for duplicate in duplicateSlots {
            retireSlot(duplicate)
        }
        pageStateRestoration.recordResolvedPage(resolvedPage, at: url)
        if changesPage, case .attempting = webContentRecoveryState {
            // A trusted Notion redirect can resolve the recovery navigation to a
            // different document before didFinish. Follow the adopted document so
            // completion cannot leave recovery stuck, but discard the old page's
            // scroll fallback and keep the same single-attempt budget.
            webContentRecoveryState = .attempting(pageID: resolvedPage.pageID)
            pageStateRestoration.discardPendingScrollRestoration()
        }
        onPageResolved?(resolvedPage)
        retryPendingUsefulContentMessage()
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation _: WKNavigation!,
        withError error: Error
    ) {
        guard isCurrent(webView) else { return }
        cancelPendingSPANavigation(outcome: .failure)
        guard !isCancellation(error) else {
            isCreatingNewPage = false
            finishNavigationRequestMeasurement(outcome: .cancelled)
            finishUsefulContentMeasurements(outcome: .cancelled)
            cancelRestorationMeasurement()
            invalidateEditorSelectionAndSuspendIfHidden()
            return
        }
        let failureState = navigationFailureState(for: error)
        if failureState != .offline, fallBackFromFailedDurableRestoration() {
            return
        }
        markWebContentRecoveryFailedIfNeeded()
        isCreatingNewPage = false
        browserLogin.restorationFailed()
        revealTopControls()
        invalidateEditorSelection()
        updateOfflineSnapshotForFailure(failureState)
        clearColdWakeSnapshot()
        publishNavigationState(failureState)
        recordDeveloperNavigationFailure(error)
        finishNavigationRequestMeasurement(outcome: .failure)
        finishUsefulContentMeasurements(outcome: .failure)
        if restorationToken != nil {
            performanceSignposter?.end(restorationToken, outcome: .failure)
        }
        restorationToken = nil
        if !panelIsVisible {
            suspendWebViewIfNeeded()
        }
    }

    func webView(_ webView: WKWebView, didFail _: WKNavigation!, withError error: Error) {
        guard isCurrent(webView) else { return }
        cancelPendingSPANavigation(outcome: .failure)
        guard !isCancellation(error) else {
            isCreatingNewPage = false
            finishNavigationRequestMeasurement(outcome: .cancelled)
            finishUsefulContentMeasurements(outcome: .cancelled)
            cancelRestorationMeasurement()
            invalidateEditorSelectionAndSuspendIfHidden()
            return
        }
        let failureState = navigationFailureState(for: error)
        if failureState != .offline, fallBackFromFailedDurableRestoration() {
            return
        }
        markWebContentRecoveryFailedIfNeeded()
        isCreatingNewPage = false
        browserLogin.restorationFailed()
        revealTopControls()
        invalidateEditorSelection()
        updateOfflineSnapshotForFailure(failureState)
        clearColdWakeSnapshot()
        publishNavigationState(failureState)
        recordDeveloperNavigationFailure(error)
        finishNavigationRequestMeasurement(outcome: .failure)
        finishUsefulContentMeasurements(outcome: .failure)
        if restorationToken != nil {
            performanceSignposter?.end(restorationToken, outcome: .failure)
        }
        restorationToken = nil
        if !panelIsVisible {
            suspendWebViewIfNeeded()
        }
    }

    private func updateOfflineSnapshotForFailure(_ failureState: NotionWebSessionState) {
        guard failureState == .offline else {
            offlineSnapshot = nil
            return
        }
        if let targetID = activeCustomURL?.id ?? activePage?.pageID,
           let stored = snapshotStore.snapshot(for: targetID)
        {
            offlineSnapshot = stored
        } else if let coldWakeSnapshotImage {
            offlineSnapshot = PageBitmapSnapshot(image: coldWakeSnapshotImage, capturedAt: nil)
        } else {
            offlineSnapshot = nil
        }
    }

    private func recordDeveloperNavigationFailure(_ error: Error) {
        #if PERCH_DEVELOPER
        let error = error as NSError
        DeveloperDiagnosticsLog.shared.recordNavigationFailure(
            "\(error.domain) \(error.code)"
        )
        #endif
    }

    private func isCancellation(_ error: Error) -> Bool {
        navigationDecisionPolicy.failureDecision(for: error, mode: browsingMode) == .cancelled
    }

    private func navigationFailureState(for error: Error) -> NotionWebSessionState {
        switch navigationDecisionPolicy.failureDecision(for: error, mode: browsingMode) {
        case .cancelled:
            return .loading
        case .offline:
            return .offline
        case let .failed(message):
            return .failed(message)
        }
    }

    static func isOfflineNavigationError(_ error: Error) -> Bool {
        NotionWebNavigationPolicy().failureDecision(for: error) == .offline
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if let inactiveSlot = pooledSlots.first(where: { $0.webView === webView && $0 !== activeSlot }) {
            #if PERCH_DEVELOPER
            DeveloperDiagnosticsLog.shared.recordRendererTermination()
            #endif
            if let page = inactiveSlot.page {
                pageStateRestoration.rendererDidTerminate(
                    page: page,
                    loadedPageID: inactiveSlot.loadedPageID
                )
            }
            retireSlot(inactiveSlot)
            return
        }
        guard isCurrent(webView) else { return }
        #if PERCH_DEVELOPER
        DeveloperDiagnosticsLog.shared.recordRendererTermination()
        #endif
        cancelPendingSPANavigation(outcome: .failure)
        reusableForSPANavigation = false
        browserLogin.cancel()
        popupCoordinator.close()
        finishNavigationRequestMeasurement(outcome: .failure)
        finishUsefulContentMeasurements(outcome: .failure)

        if restorationToken != nil {
            performanceSignposter?.end(restorationToken, outcome: .failure)
            restorationToken = nil
        }

        revealTopControls()
        invalidateEditorSelection()
        refreshDOMBridges(afterTerminationOf: webView)
        let page = activePage
        pageStateRestoration.rendererDidTerminate(
            page: page,
            loadedPageID: loadedPageID
        )
        // Notion pages and custom pinned URLs both get one automatic reload.
        guard let target = activeRecoveryTarget else {
            clearColdWakeSnapshot()
            publishNavigationState(.failed("Notion couldn't reload after its web content stopped."))
            return
        }

        switch webContentRecoveryState {
        case .attempting(pageID: target.id), .failed(pageID: target.id):
            webContentRecoveryState = .failed(pageID: target.id)
            pageStateRestoration.discardPendingScrollRestoration()
            clearColdWakeSnapshot()
            publishNavigationState(.failed(Self.rendererRecoveryFailureMessage(
                isCustomURL: page == nil
            )))
            return
        case .ready, .attempting, .failed:
            webContentRecoveryState = .attempting(pageID: target.id)
        }

        guard panelIsVisible else {
            // Don't rebuild the page for a panel nobody can see. It stays unloaded
            // and reloads once, with its scroll fallback, the next time the panel shows.
            loadedPageID = nil
            loadedRequestURL = nil
            deferredRendererRecoveryPageID = target.id
            clearColdWakeSnapshot()
            publishNavigationState(.unloaded)
            suspendWebViewIfNeeded()
            return
        }
        reloadAfterRendererTermination(webView, target: target)
    }

    private func reloadAfterRendererTermination(
        _ webView: WKWebView,
        target: (id: String, url: URL)
    ) {
        deferredRendererRecoveryPageID = nil
        loadedPageID = target.id
        loadedRequestURL = target.url
        if panelIsVisible {
            setColdWakeSnapshotImage(snapshotStore.image(for: target.id))
        } else {
            clearColdWakeSnapshot()
        }
        publishNavigationState(.loading)
        rendererRecoveryToUsefulContentToken = performanceSignposter?.begin(
            .rendererRecoveryToUsefulContent
        )
        beginNavigationRequestMeasurement(preservingUsefulContentContext: true)
        loadRequest(webView, URLRequest(url: target.url))
    }

    /// The page or custom URL a crashed renderer should come back to.
    private var activeRecoveryTarget: (id: String, url: URL)? {
        if let activePage {
            return (activePage.pageID, activePage.canonicalURL)
        }
        if let activeCustomURL {
            return (activeCustomURL.id, activeCustomURL.canonicalURL)
        }
        return nil
    }

    static func rendererRecoveryFailureMessage(isCustomURL: Bool) -> String {
        isCustomURL
            ? "This page couldn't reload after its web content stopped."
            : "Notion couldn't reload after its web content stopped."
    }

    private func markWebContentRecoveryFailedIfNeeded() {
        guard case let .attempting(pageID) = webContentRecoveryState else { return }
        webContentRecoveryState = .failed(pageID: pageID)
        pageStateRestoration.discardPendingScrollRestoration()
    }

    private func fallBackFromFailedDurableRestoration() -> Bool {
        guard let activePage,
              let canonicalURL = pageStateRestoration
                .canonicalFallbackAfterFailedDurableRestoration(for: activePage)
        else {
            return false
        }
        load(canonicalURL, pageID: activePage.pageID)
        return true
    }
}

extension NotionWebSession: WKUIDelegate {
    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures _: WKWindowFeatures
    ) -> WKWebView? {
        guard isCurrent(webView) else { return nil }
        return handleNewWindowRequest(
            navigationAction.request,
            configuration: configuration,
            in: webView
        )
    }

    func handleNewWindowRequest(
        _ request: URLRequest,
        configuration: WKWebViewConfiguration,
        in webView: WKWebView
    ) -> WKWebView? {
        guard isCurrent(webView) else { return nil }
        switch navigationDecisionPolicy.newWindowDecision(for: request, mode: browsingMode) {
        case .createPopup:
            return popupCoordinator.present(using: configuration)
        case let .openExternally(url):
            openURL(url)
        case .ignore:
            break
        }
        return nil
    }
}

@MainActor
private final class SnapshotTerminationGate {
    private var continuation: CheckedContinuation<NSImage?, Never>?

    init(_ continuation: CheckedContinuation<NSImage?, Never>) {
        self.continuation = continuation
    }

    func resume(with image: NSImage?) {
        guard let continuation else { return }
        self.continuation = nil
        continuation.resume(returning: image)
    }
}
