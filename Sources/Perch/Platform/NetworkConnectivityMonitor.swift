import Combine
import Foundation
import Network

enum NetworkConnectivityStatus: Equatable, Sendable {
    case unknown
    case online
    case offline

    var isOffline: Bool {
        self == .offline
    }

    var isOnline: Bool {
        self == .online
    }
}

@MainActor
protocol NetworkConnectivityMonitoring: AnyObject {
    var status: NetworkConnectivityStatus { get }
    var statusPublisher: AnyPublisher<NetworkConnectivityStatus, Never> { get }
    func start()
    func stop()
}

/// Fixed connectivity source for tests and deterministic defaults.
@MainActor
final class StaticNetworkConnectivityMonitor: NetworkConnectivityMonitoring {
    private let subject: CurrentValueSubject<NetworkConnectivityStatus, Never>

    var status: NetworkConnectivityStatus {
        subject.value
    }

    var statusPublisher: AnyPublisher<NetworkConnectivityStatus, Never> {
        subject.eraseToAnyPublisher()
    }

    init(status: NetworkConnectivityStatus = .online) {
        subject = CurrentValueSubject(status)
    }

    func setStatus(_ newStatus: NetworkConnectivityStatus) {
        guard subject.value != newStatus else { return }
        subject.send(newStatus)
    }

    func start() {}
    func stop() {}
}

typealias NetworkConnectivityDelayScheduler = @MainActor (
    TimeInterval,
    @escaping @MainActor () -> Void
) -> AnyCancellable

/// Observes macOS network reachability via `NWPathMonitor` and publishes a
/// debounced connectivity state on `@MainActor`.
///
/// - The first path sample is published immediately so launch-time checks
///   (prewarm, cache maintenance, cold loads) see real connectivity right away.
/// - Drops to `.offline` debounce briefly (`offlineDebounceDelay`) to absorb
///   transient interface handoffs without flickering banners.
/// - Recoveries from `.offline` to `.online` wait `reconnectSettleDelay` so
///   DHCP/DNS settle before `NotionWebSession` triggers an automatic reload.
@MainActor
final class NetworkConnectivityMonitor: NetworkConnectivityMonitoring, ObservableObject {
    static let defaultOfflineDebounceDelay: TimeInterval = 0.25
    static let defaultReconnectSettleDelay: TimeInterval = 1.5

    @Published private(set) var status: NetworkConnectivityStatus = .unknown

    var statusPublisher: AnyPublisher<NetworkConnectivityStatus, Never> {
        $status.eraseToAnyPublisher()
    }

    private let offlineDebounceDelay: TimeInterval
    private let reconnectSettleDelay: TimeInterval
    private let scheduleDelay: NetworkConnectivityDelayScheduler
    private let startRawMonitor: (@escaping @Sendable (NetworkConnectivityStatus) -> Void) -> (@Sendable () -> Void)

    private var stopRawMonitor: (@Sendable () -> Void)?
    private var pendingTransitionTimer: AnyCancellable?
    private var pendingTransitionStatus: NetworkConnectivityStatus?
    private var transitionGeneration: UInt = 0
    private var isStarted = false

    init(
        offlineDebounceDelay: TimeInterval = NetworkConnectivityMonitor.defaultOfflineDebounceDelay,
        reconnectSettleDelay: TimeInterval = NetworkConnectivityMonitor.defaultReconnectSettleDelay,
        scheduleDelay: @escaping NetworkConnectivityDelayScheduler = NetworkConnectivityMonitor.defaultScheduleDelay,
        startRawMonitor: (
            (@escaping @Sendable (NetworkConnectivityStatus) -> Void) -> (@Sendable () -> Void)
        )? = nil
    ) {
        self.offlineDebounceDelay = max(0, offlineDebounceDelay)
        self.reconnectSettleDelay = max(0, reconnectSettleDelay)
        self.scheduleDelay = scheduleDelay
        self.startRawMonitor = startRawMonitor ?? Self.makeLivePathMonitorStarter()
    }

    deinit {
        stopRawMonitor?()
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true
        stopRawMonitor = startRawMonitor { [weak self] rawStatus in
            Task { @MainActor [weak self] in
                self?.handleRawStatus(rawStatus)
            }
        }
    }

    func stop() {
        guard isStarted else { return }
        isStarted = false
        cancelPendingTransition()
        stopRawMonitor?()
        stopRawMonitor = nil
    }

    /// Processes a raw path status update. Internal so tests can drive exact
    /// transition sequences deterministically.
    func handleRawStatus(_ rawStatus: NetworkConnectivityStatus) {
        guard rawStatus != .unknown else { return }

        // First observation publishes immediately so startup decisions don't race.
        if status == .unknown {
            cancelPendingTransition()
            status = rawStatus
            return
        }

        // Returning to the current published status cancels any pending flap.
        if rawStatus == status {
            cancelPendingTransition()
            return
        }

        // Ignore duplicate scheduling for the same target state.
        if pendingTransitionStatus == rawStatus, pendingTransitionTimer != nil {
            return
        }

        let delay: TimeInterval = switch (status, rawStatus) {
        case (.offline, .online):
            reconnectSettleDelay
        case (.online, .offline):
            offlineDebounceDelay
        default:
            0
        }

        cancelPendingTransition()
        guard delay > 0 else {
            status = rawStatus
            return
        }

        transitionGeneration &+= 1
        let generation = transitionGeneration
        pendingTransitionStatus = rawStatus
        pendingTransitionTimer = scheduleDelay(delay) { [weak self] in
            guard let self, self.transitionGeneration == generation else { return }
            self.pendingTransitionTimer = nil
            self.pendingTransitionStatus = nil
            self.status = rawStatus
        }
    }

    private func cancelPendingTransition() {
        transitionGeneration &+= 1
        pendingTransitionTimer?.cancel()
        pendingTransitionTimer = nil
        pendingTransitionStatus = nil
    }

    static func defaultScheduleDelay(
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

    private static func makeLivePathMonitorStarter()
        -> (@escaping @Sendable (NetworkConnectivityStatus) -> Void) -> (@Sendable () -> Void)
    {
        { onUpdate in
            let monitor = NWPathMonitor()
            let queue = DispatchQueue(
                label: "com.fantomsuj.Perch.network-connectivity-monitor",
                qos: .utility
            )
            monitor.pathUpdateHandler = { path in
                let mapped: NetworkConnectivityStatus =
                    path.status == .satisfied ? .online : .offline
                onUpdate(mapped)
            }
            monitor.start(queue: queue)
            return {
                monitor.cancel()
            }
        }
    }
}
