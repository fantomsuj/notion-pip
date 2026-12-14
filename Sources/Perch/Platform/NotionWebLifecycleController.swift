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
    /// Called when the hidden RSS check exceeds `memoryHighWaterBytes`. Return
    /// `true` when non-active pooled web views were evicted to relieve memory
    /// so the active view stays warm; return `false` to evict the active view.
    var onMemoryThresholdExceeded: (@MainActor () -> Bool)?

    private var stateBeforeSuspension: NotionWebSessionState = .unloaded
    private var evictionIsProtected = false
    private(set) var isOffline = false

    private let idleDelay: TimeInterval
    private let scheduleEviction: NotionWebEvictionScheduler
    private let memoryCheckInterval: TimeInterval
    private let memoryHighWaterBytes: UInt64
    private let scheduleMemoryCheck: NotionWebEvictionScheduler
    private let readMemoryFootprintBytes: @MainActor () -> UInt64?
    private var idleTimer: AnyCancellable?
    private var memoryCheckTimer: AnyCancellable?
    private var idleGeneration: UInt = 0

    init(
        initialState: NotionWebSessionState = .unloaded,
        idleDelay: TimeInterval = NotionWebSession.hiddenIdleEvictionDelay,
        scheduleEviction: @escaping NotionWebEvictionScheduler =
            NotionWebSession.scheduleOnMainActor(after:action:),
        memoryCheckInterval: TimeInterval = NotionWebSession.hiddenMemoryCheckInterval,
        memoryHighWaterBytes: UInt64 = NotionWebSession.hiddenMemoryHighWaterBytes,
        scheduleMemoryCheck: @escaping NotionWebEvictionScheduler =
            NotionWebSession.scheduleOnMainActor(after:action:),
        readMemoryFootprintBytes: @escaping @MainActor () -> UInt64? = { nil }
    ) {
        self.idleDelay = idleDelay
        self.scheduleEviction = scheduleEviction
        self.memoryCheckInterval = memoryCheckInterval
        self.memoryHighWaterBytes = memoryHighWaterBytes
        self.scheduleMemoryCheck = scheduleMemoryCheck
        self.readMemoryFootprintBytes = readMemoryFootprintBytes
        state = initialState
    }

    var isVisible: Bool {
        visibility == .visible
    }

    /// Keep a retained `WKWebView` mounted in the ordered-out panel while stashed
    /// so WebKit does not tear down its layer tree on every hide/show cycle.
    func shouldHostWebView(hasWebView: Bool) -> Bool {
        hasWebView && state != .unloaded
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
        scheduleMemoryFootprintCheck()
        return true
    }

    // Only a retained, suspended renderer needs a deadline. A callback already
    // queued before a show/hide cycle must never consume the next stash's timer.
    private func scheduleIdleEviction() {
        guard !isVisible, state == .suspended else { return }
        let generation = idleGeneration
        idleTimer = scheduleEviction(idleDelay) { [weak self] in
            guard let self, self.idleGeneration == generation else { return }
            self.idleTimer = nil
            if self.evictionIsProtected || self.isOffline {
                self.scheduleIdleEviction()
            } else {
                self.requestEvictionIfEligible()
            }
        }
    }

    private func scheduleMemoryFootprintCheck() {
        guard !isVisible, state == .suspended, memoryCheckInterval > 0 else { return }
        let generation = idleGeneration
        memoryCheckTimer = scheduleMemoryCheck(memoryCheckInterval) { [weak self] in
            guard let self, self.idleGeneration == generation else { return }
            self.memoryCheckTimer = nil
            guard !self.isVisible, self.state == .suspended else { return }
            if !self.evictionIsProtected,
               !self.isOffline,
               let footprintBytes = self.readMemoryFootprintBytes(),
               footprintBytes > self.memoryHighWaterBytes
            {
                if self.onMemoryThresholdExceeded?() == true {
                    self.scheduleMemoryFootprintCheck()
                } else {
                    self.requestEvictionIfEligible()
                }
            } else {
                self.scheduleMemoryFootprintCheck()
            }
        }
    }

    func cancelIdleEviction() {
        guard idleTimer != nil || memoryCheckTimer != nil else { return }
        idleGeneration &+= 1
        idleTimer = nil
        memoryCheckTimer = nil
    }

    func setEvictionProtected(_ isProtected: Bool) {
        evictionIsProtected = isProtected
    }

    /// Prevents idle and background RSS eviction while offline so live Notion
    /// pages stay warm across stashes until connectivity returns. Critical OS
    /// memory pressure still evicts via `ignoringProtection: true`.
    func setOffline(_ offline: Bool) {
        guard isOffline != offline else { return }
        isOffline = offline
        if !offline, !isVisible, state == .suspended {
            if idleTimer == nil {
                scheduleIdleEviction()
            }
            if memoryCheckTimer == nil {
                scheduleMemoryFootprintCheck()
            }
        }
    }

    @discardableResult
    func requestEvictionIfEligible(ignoringProtection: Bool = false) -> Bool {
        guard state == .suspended,
              visibility == .hidden,
              ignoringProtection || (!evictionIsProtected && !isOffline)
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
