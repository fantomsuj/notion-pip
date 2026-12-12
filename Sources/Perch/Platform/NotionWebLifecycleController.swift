import Combine
import Foundation

/// Owns the hosting, suspension, and eviction policy for the live Notion web view.
///
/// The controller deliberately does not retain WebKit objects. `NotionWebSession` remains
/// responsible for creating and retiring those MainActor-bound objects and executes the
/// commands produced by this policy boundary.
@MainActor
final class NotionWebLifecycleController: ObservableObject {
    enum Visibility: Equatable {
        case visible
        case hidden
    }

    enum ResumeCommand: Equatable {
        case none
        case restorePreviousState(NotionWebSessionState)
        case loadActivePage
    }

    @Published private(set) var state: NotionWebSessionState
    @Published private(set) var visibility: Visibility = .visible

    var onEvictionRequested: (@MainActor () -> Void)?

    private var stateBeforeSuspension: NotionWebSessionState = .unloaded
    private var evictionIsProtected = false

    private let idleDelay: TimeInterval
    private let scheduleEviction: NotionWebEvictionScheduler
    private var idleTimer: AnyCancellable?
    private var idleGeneration: UInt = 0

    init(
        initialState: NotionWebSessionState = .unloaded,
        idleDelay: TimeInterval = NotionWebSession.hiddenIdleEvictionDelay,
        scheduleEviction: @escaping NotionWebEvictionScheduler =
            NotionWebSession.scheduleOnMainActor(after:action:)
    ) {
        self.idleDelay = idleDelay
        self.scheduleEviction = scheduleEviction
        state = initialState
    }

    var isVisible: Bool {
        visibility == .visible
    }

    func shouldHostWebView(hasWebView: Bool) -> Bool {
        isVisible && state != .suspended && hasWebView
    }

    func setState(_ state: NotionWebSessionState) {
        self.state = state
    }

    func publishNavigationState(_ navigationState: NotionWebSessionState) {
        if state == .suspended {
            stateBeforeSuspension = navigationState
        } else {
            state = navigationState
        }
    }

    func panelDidHide() {
        visibility = .hidden
    }

    func panelDidShow(hasWebView: Bool, hasActivePage: Bool) -> ResumeCommand {
        cancelIdleEviction()
        visibility = .visible

        guard state == .suspended else {
            return !hasWebView && hasActivePage ? .loadActivePage : .none
        }
        guard hasActivePage else {
            let restoredState: NotionWebSessionState = hasWebView
                ? stateBeforeSuspension
                : .unloaded
            state = restoredState
            return .restorePreviousState(restoredState)
        }
        guard hasWebView else {
            return .loadActivePage
        }
        let restoredState = stateBeforeSuspension == .suspended
            ? NotionWebSessionState.active
            : stateBeforeSuspension
        state = restoredState
        return .restorePreviousState(restoredState)
    }

    @discardableResult
    func suspend(hasWebView: Bool) -> Bool {
        guard hasWebView, state != .suspended else { return false }
        stateBeforeSuspension = state
        state = .suspended
        scheduleIdleEviction()
        return true
    }

    // Only a retained, suspended renderer needs a deadline. A callback already
    // queued before a show/hide cycle must never consume the next stash's timer.
    private func scheduleIdleEviction() {
        guard !isVisible, state == .suspended else { return }
        let generation = idleGeneration
        idleTimer = scheduleEviction(idleDelay) { [weak self] in
            guard let self, self.idleGeneration == generation else { return }
            self.cancelIdleEviction()
            if self.evictionIsProtected {
                self.scheduleIdleEviction()
            } else {
                self.requestEvictionIfEligible()
            }
        }
    }

    func cancelIdleEviction() {
        guard idleTimer != nil else { return }
        idleGeneration &+= 1
        idleTimer = nil
    }

    func setEvictionProtected(_ isProtected: Bool) {
        evictionIsProtected = isProtected
    }

    @discardableResult
    func requestEvictionIfEligible(ignoringProtection: Bool = false) -> Bool {
        guard state == .suspended,
              visibility == .hidden,
              ignoringProtection || !evictionIsProtected
        else {
            return false
        }
        cancelIdleEviction()
        onEvictionRequested?()
        return true
    }

    func didEvictWebView() {
        state = .unloaded
    }
}
