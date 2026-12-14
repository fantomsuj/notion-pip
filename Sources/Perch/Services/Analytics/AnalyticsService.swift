import Combine
import Foundation
import OSLog

/// Records anonymous usage events and sends them to PostHog in small batches.
///
/// Off entirely when the build has no PostHog key. When the person turns
/// sharing off, queued events are dropped, the random ID is deleted, and
/// nothing more is sent until they turn it back on (which makes a new ID).
@MainActor
final class AnalyticsService: ObservableObject {
    /// The person's choice in Settings.
    @Published private(set) var isEnabled: Bool

    /// Whether this build can send analytics at all.
    var isAvailable: Bool { configuration != nil }

    var pendingEventCount: Int { queue.count }

    private let configuration: AnalyticsConfiguration?
    private let preferences: AnalyticsPreferenceStore
    private let uncleanExitMonitor: UncleanExitMonitor
    private let transport: any AnalyticsTransporting
    private let context: AnalyticsContext
    private let now: @MainActor () -> Date
    private let flushDelay: Duration
    private let maxBatchSize: Int
    private let maxQueuedEvents: Int
    private let logger = Logger(subsystem: "com.fantomsuj.Perch", category: "analytics")

    private var queue: [AnalyticsQueuedEvent] = []
    private var nextSequence: UInt64 = 0
    private var flushTask: Task<Void, Never>?
    private var isSending = false
    private var lastPanelVisibility: Bool?

    init(
        configuration: AnalyticsConfiguration?,
        context: AnalyticsContext,
        preferences: AnalyticsPreferenceStore = AnalyticsPreferenceStore(),
        uncleanExitMonitor: UncleanExitMonitor = UncleanExitMonitor(),
        transport: any AnalyticsTransporting = URLSessionAnalyticsTransport(),
        now: @escaping @MainActor () -> Date = { Date() },
        flushDelay: Duration = .seconds(30),
        maxBatchSize: Int = 20,
        maxQueuedEvents: Int = 200
    ) {
        self.configuration = configuration
        self.context = context
        self.preferences = preferences
        self.uncleanExitMonitor = uncleanExitMonitor
        self.transport = transport
        self.now = now
        self.flushDelay = flushDelay
        self.maxBatchSize = maxBatchSize
        self.maxQueuedEvents = maxQueuedEvents
        isEnabled = preferences.loadEnabled()
    }

    /// Records the launch, plus an unclean exit if the last run didn't quit
    /// normally.
    func applicationDidFinishLaunching() {
        if let previousVersion = uncleanExitMonitor.beginRun(version: context.appVersion) {
            record(.appUncleanExit(previousVersion: previousVersion))
        }
        record(.appLaunched)
    }

    /// Marks this run as a normal quit and sends what is queued, waiting at
    /// most `timeout`.
    func prepareForTermination(timeout: Duration = .seconds(2)) async {
        uncleanExitMonitor.endRun()
        flushTask?.cancel()
        flushTask = nil
        // Cancelling the flush cancels its request, so quitting never waits
        // on a slow network for longer than `timeout`.
        let flushing = Task { @MainActor [weak self] in
            await self?.flush()
        }
        let deadline = Task {
            try? await Task.sleep(for: timeout)
            flushing.cancel()
        }
        await flushing.value
        deadline.cancel()
    }

    func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        preferences.saveEnabled(enabled)
        isEnabled = enabled
        if !enabled {
            queue.removeAll()
            flushTask?.cancel()
            flushTask = nil
            preferences.removeAnonymousID()
        }
    }

    /// Records a change the person made in Settings.
    func recordSettingChanged(_ setting: AnalyticsSetting, enabled: Bool) {
        record(.settingChanged(setting, enabled: enabled))
    }

    /// Records the panel appearing or being put away. Repeated reports of the
    /// same state count once, and the state at launch isn't counted.
    func recordPanelVisibility(_ isVisible: Bool) {
        defer { lastPanelVisibility = isVisible }
        guard let lastPanelVisibility else {
            if isVisible { record(.panelShown) }
            return
        }
        guard lastPanelVisibility != isVisible else { return }
        record(isVisible ? .panelShown : .panelHidden)
    }

    func record(_ event: AnalyticsEvent) {
        guard isEnabled, configuration != nil else { return }
        queue.append(AnalyticsQueuedEvent(sequence: nextSequence, event: event, timestamp: now()))
        nextSequence &+= 1
        if queue.count > maxQueuedEvents {
            queue.removeFirst(queue.count - maxQueuedEvents)
        }
        if queue.count >= maxBatchSize {
            flushTask?.cancel()
            flushTask = Task { @MainActor [weak self] in
                guard let self else { return }
                self.flushTask = nil
                await self.flush()
            }
        } else {
            scheduleFlush()
        }
    }

    /// Sends everything queued. Events that fail to send stay queued for the
    /// next attempt.
    func flush() async {
        guard isEnabled, let configuration, !isSending else { return }
        isSending = true
        defer { isSending = false }
        while !queue.isEmpty, isEnabled {
            let batch = Array(queue.prefix(maxBatchSize))
            let distinctID = preferences.anonymousID()
            do {
                let body = try PostHogBatchEncoder.body(
                    for: batch,
                    apiKey: configuration.apiKey,
                    distinctID: distinctID,
                    context: context
                )
                try await transport.send(body, to: configuration.batchURL)
            } catch {
                logger.debug("Analytics batch not sent; will retry later")
                return
            }
            // Sharing may have been turned off while the request was out.
            guard isEnabled else { return }
            let sent = Set(batch.map(\.sequence))
            queue.removeAll { sent.contains($0.sequence) }
        }
    }

    private func scheduleFlush() {
        guard flushTask == nil else { return }
        let delay = flushDelay
        flushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.flushTask = nil
            await self.flush()
        }
    }
}

extension AnalyticsService {
    /// The service for this copy of Perch, configured from its Info.plist.
    static func live(bundle: Bundle = .main) -> AnalyticsService {
        let info = bundle.infoDictionary ?? [:]
        #if PERCH_DEVELOPER
        let isDeveloperBuild = true
        #else
        let isDeveloperBuild = false
        #endif
        return AnalyticsService(
            configuration: AnalyticsConfiguration(infoDictionary: info),
            context: AnalyticsContext(
                infoDictionary: info,
                operatingSystemVersion: ProcessInfo.processInfo.operatingSystemVersion,
                isDeveloperBuild: isDeveloperBuild
            )
        )
    }
}
