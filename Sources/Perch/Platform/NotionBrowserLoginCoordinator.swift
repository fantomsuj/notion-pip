import AppKit
import Combine
import WebKit

/// Owns one browser handoff through the first successful navigation back to
/// the saved page. The session retains control of the web view and navigation.
@MainActor
final class NotionBrowserLoginCoordinator {
    var currentPage: @MainActor () -> NotionPageReference? = { nil }
    var currentView: @MainActor () -> WKWebView? = { nil }
    var onStateChange: (@MainActor (NotionBrowserLoginState) -> Void)?
    var onRestore: (@MainActor (NotionPageReference) -> Void)?

    private let makeSession: NotionBrowserAuthenticationSessionFactory
    private let presentationAnchor: @MainActor (WKWebView) -> NSWindow?
    private let currentURL: @MainActor (WKWebView) -> URL?
    private let redeem: NotionBrowserHandoffRedeemer
    private let scheduleTimeout: NotionWebEvictionScheduler

    private var state: NotionBrowserLoginState = .idle {
        didSet {
            if oldValue != state { onStateChange?(state) }
        }
    }
    private var generation: UInt = 0
    private var authentication: (any NotionBrowserAuthenticationSession)?
    private var redemption: AnyCancellable?
    private var timeout: AnyCancellable?
    private var restoringPageID: String?

    init(
        makeSession: @escaping NotionBrowserAuthenticationSessionFactory,
        presentationAnchor: @escaping @MainActor (WKWebView) -> NSWindow?,
        currentURL: @escaping @MainActor (WKWebView) -> URL?,
        redeem: @escaping NotionBrowserHandoffRedeemer,
        scheduleTimeout: @escaping NotionWebEvictionScheduler
    ) {
        self.makeSession = makeSession
        self.presentationAnchor = presentationAnchor
        self.currentURL = currentURL
        self.redeem = redeem
        self.scheduleTimeout = scheduleTimeout
    }

    func routeDidChange(to url: URL?) {
        if NotionBrowserHandoffRoute.isLoginURL(url) {
            if state == .idle { state = .loginRequired }
        } else if restoringPageID == nil, state != .idle {
            cancel()
        }
    }

    func performAction() {
        switch state {
        case .restorationFailed:
            guard let page = currentPage() else { return }
            cancel()
            onRestore?(page)
        case .loginRequired, .failed:
            start()
        case .idle, .openingBrowser, .redeeming:
            break
        }
    }

    func start() {
        switch state {
        case .loginRequired, .failed: break
        default: return
        }
        let unavailable = NotionBrowserLoginState.failed(
            "Browser sign-in could not open. Continue with email or SSO below."
        )
        guard let view = currentView(), isLogin(view),
              let anchor = presentationAnchor(view), let pageID = currentPage()?.pageID
        else {
            finish(unavailable)
            return
        }

        generation &+= 1
        let attempt = generation
        state = .openingBrowser
        let session = makeSession(
            NotionBrowserHandoffRoute.startURL,
            NotionBrowserHandoffRoute.callbackScheme,
            anchor
        ) { [weak self] result in
            Task { @MainActor [weak self] in
                self?.authenticated(result, attempt: attempt, pageID: pageID)
            }
        }
        authentication = session
        if !session.start() {
            authentication = nil
            finish(unavailable)
        }
    }

    private func authenticated(
        _ result: NotionBrowserAuthenticationResult,
        attempt: UInt,
        pageID: String
    ) {
        guard generation == attempt, state == .openingBrowser,
              currentPage()?.pageID == pageID else { return }
        authentication = nil
        switch result {
        case .cancelled:
            finish(.loginRequired)
        case .failed:
            finish(.failed("Browser sign-in did not finish. Continue with email or SSO below."))
        case let .callback(url):
            guard let code = NotionBrowserHandoffRoute.code(from: url),
                  let view = currentView(), isLogin(view) else {
                finish(.failed("Notion returned an invalid sign-in handoff. Continue with email or SSO below."))
                return
            }
            beginRedemption(code, in: view, attempt: attempt, pageID: pageID)
        }
    }

    private func beginRedemption(_ code: String, in view: WKWebView, attempt: UInt, pageID: String) {
        state = .redeeming
        timeout = scheduleTimeout(15) { [weak self, weak view] in
            guard let self, let view, self.generation == attempt, self.state == .redeeming,
                  self.currentView() === view, self.currentPage()?.pageID == pageID else { return }
            if self.isLogin(view) {
                self.finish(.failed("Notion did not finish browser sign-in. Continue with email or SSO below."))
            } else {
                self.finish(.restorationFailed("Notion signed in, but the saved page did not finish loading."))
            }
        }
        let work = redeem(view, code) { [weak self, weak view] result in
            guard let self, let view, self.generation == attempt, self.state == .redeeming,
                  self.restoringPageID == nil, self.currentView() === view,
                  let page = self.currentPage(), page.pageID == pageID, self.isLogin(view)
            else { return }
            guard case .success(true) = result else {
                self.finish(.failed("Browser sign-in is unavailable. Continue with email or SSO below."))
                return
            }
            self.restoringPageID = pageID
            self.redemption = nil
            self.onRestore?(page)
        }
        // The injected redeemer can finish before returning its cancellation token.
        if generation == attempt, state == .redeeming, restoringPageID == nil {
            redemption = work
        } else {
            work.cancel()
        }
    }

    func finishRestoration(at url: URL?) {
        guard let pageID = restoringPageID, let url else { return }
        if let restored = try? NotionPageReference(validating: url), restored.pageID == pageID {
            finish(.idle)
        } else if NotionBrowserHandoffRoute.isLoginURL(url) {
            finish(.failed("Notion did not accept browser sign-in. Continue with email or SSO below."))
        }
    }

    func restorationFailed() {
        guard restoringPageID != nil else { return }
        finish(.restorationFailed("Notion signed in, but the saved page did not reload."))
    }

    func cancel() {
        finish(.idle)
    }

    private func isLogin(_ view: WKWebView) -> Bool {
        NotionBrowserHandoffRoute.isLoginURL(currentURL(view))
    }

    private func finish(_ next: NotionBrowserLoginState) {
        // Invalidate callbacks before cancelling work, including synchronous completions.
        generation &+= 1
        authentication?.cancel()
        authentication = nil
        redemption = nil
        timeout = nil
        restoringPageID = nil
        state = next
    }
}
