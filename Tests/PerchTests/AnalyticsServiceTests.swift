import Foundation
import XCTest
@testable import Perch

@MainActor
final class AnalyticsServiceTests: XCTestCase {
    private let configuration = AnalyticsConfiguration(
        apiKey: "phc_testprojectkey",
        host: "https://eu.i.posthog.com/"
    )
    private let context = AnalyticsContext(
        appVersion: "0.1.6",
        appBuild: "9",
        osVersion: "15.2",
        isDeveloperBuild: false
    )

    func testConfigurationRequiresAProjectKeyAndHTTPS() {
        XCTAssertNil(AnalyticsConfiguration(apiKey: nil, host: nil))
        XCTAssertNil(AnalyticsConfiguration(apiKey: "", host: nil))
        XCTAssertNil(AnalyticsConfiguration(apiKey: "not-a-key", host: nil))
        XCTAssertNil(AnalyticsConfiguration(apiKey: "phc_testprojectkey", host: "http://us.i.posthog.com"))
        XCTAssertEqual(
            AnalyticsConfiguration(apiKey: "phc_testprojectkey", host: "")?.batchURL.absoluteString,
            "https://us.i.posthog.com/batch/"
        )
        XCTAssertEqual(configuration?.batchURL.absoluteString, "https://eu.i.posthog.com/batch/")
    }

    func testConfigurationReadsInfoPlistKeys() {
        let parsed = AnalyticsConfiguration(infoDictionary: [
            "PerchAnalyticsAPIKey": "phc_testprojectkey",
            "PerchAnalyticsHost": "https://us.i.posthog.com",
        ])
        XCTAssertEqual(parsed?.apiKey, "phc_testprojectkey")
        XCTAssertNil(AnalyticsConfiguration(infoDictionary: ["PerchAnalyticsAPIKey": ""]))
    }

    func testBuildWithoutKeyRecordsNothing() async throws {
        let transport = RecordingAnalyticsTransport()
        let service = AnalyticsService(
            configuration: nil,
            context: context,
            preferences: AnalyticsPreferenceStore(defaults: try makeDefaults()),
            uncleanExitMonitor: UncleanExitMonitor(defaults: try makeDefaults()),
            transport: transport,
            flushDelay: .seconds(3600)
        )

        XCTAssertFalse(service.isAvailable)
        service.record(.appLaunched)
        await service.flush()

        XCTAssertEqual(service.pendingEventCount, 0)
        XCTAssertTrue(transport.bodies.isEmpty)
    }

    func testSharingIsOnByDefault() throws {
        let service = try makeService(transport: RecordingAnalyticsTransport())
        XCTAssertTrue(service.isEnabled)
    }

    func testFlushSendsAnonymousBatchWithoutPersonProfileOrGeoIP() async throws {
        let transport = RecordingAnalyticsTransport()
        let service = try makeService(transport: transport)

        service.record(.panelShown)
        service.recordSettingChanged(.holdToPeek, enabled: true)
        await service.flush()

        XCTAssertEqual(service.pendingEventCount, 0)
        XCTAssertEqual(transport.urls, [URL(string: "https://eu.i.posthog.com/batch/")])
        let body = try XCTUnwrap(transport.jsonBodies.first)
        XCTAssertEqual(body["api_key"] as? String, "phc_testprojectkey")
        let batch = try XCTUnwrap(body["batch"] as? [[String: Any]])
        XCTAssertEqual(batch.map { $0["event"] as? String }, ["panel_shown", "setting_changed"])
        let properties = try XCTUnwrap(batch[1]["properties"] as? [String: Any])
        XCTAssertEqual(properties["setting"] as? String, "hold_to_peek")
        XCTAssertEqual(properties["enabled"] as? Bool, true)
        XCTAssertEqual(properties["$process_person_profile"] as? Bool, false)
        XCTAssertEqual(properties["$geoip_disable"] as? Bool, true)
        XCTAssertEqual(properties["app_version"] as? String, "0.1.6")
        XCTAssertEqual(properties["os_version"] as? String, "15.2")
        let distinctID = try XCTUnwrap(properties["distinct_id"] as? String)
        XCTAssertNotNil(UUID(uuidString: distinctID))
    }

    func testEveryEventSendsOnlyKnownPropertyNames() {
        let allowed: Set<String> = ["previous_version", "setting", "enabled", "slot"]
        let events: [AnalyticsEvent] = [
            .appLaunched,
            .appUncleanExit(previousVersion: "0.1.5"),
            .panelShown,
            .panelHidden,
            .globalShortcutChanged,
            .webRendererTerminated(.active),
            .webRendererTerminated(.pooled),
        ] + AnalyticsSetting.allCases.map { .settingChanged($0, enabled: false) }

        for event in events {
            XCTAssertTrue(
                Set(event.properties.keys).isSubset(of: allowed),
                "\(event.name) sends unexpected properties \(event.properties.keys)"
            )
        }
    }

    func testTurningSharingOffDropsQueueAndDeletesID() async throws {
        let defaults = try makeDefaults()
        let transport = RecordingAnalyticsTransport()
        let service = try makeService(transport: transport, defaults: defaults)

        service.record(.appLaunched)
        await service.flush()
        let firstID = try XCTUnwrap(defaults.string(forKey: AnalyticsPreferenceStore.anonymousIDKey))

        service.record(.panelShown)
        service.setEnabled(false)
        XCTAssertEqual(service.pendingEventCount, 0)
        XCTAssertNil(defaults.string(forKey: AnalyticsPreferenceStore.anonymousIDKey))

        service.record(.panelHidden)
        await service.flush()
        XCTAssertEqual(transport.bodies.count, 1)
        XCTAssertFalse(AnalyticsPreferenceStore(defaults: defaults).loadEnabled())

        service.setEnabled(true)
        service.record(.panelShown)
        await service.flush()
        let newID = try XCTUnwrap(defaults.string(forKey: AnalyticsPreferenceStore.anonymousIDKey))
        XCTAssertNotEqual(firstID, newID)
    }

    func testFailedSendKeepsEventsForNextFlush() async throws {
        let transport = RecordingAnalyticsTransport()
        transport.failuresRemaining = 1
        let service = try makeService(transport: transport)

        service.record(.appLaunched)
        await service.flush()
        XCTAssertEqual(service.pendingEventCount, 1)

        await service.flush()
        XCTAssertEqual(service.pendingEventCount, 0)
        XCTAssertEqual(transport.bodies.count, 1)
    }

    func testQueueIsCapped() throws {
        let service = try makeService(
            transport: RecordingAnalyticsTransport(),
            maxBatchSize: 1000,
            maxQueuedEvents: 3
        )
        for _ in 0..<10 {
            service.record(.panelShown)
        }
        XCTAssertEqual(service.pendingEventCount, 3)
    }

    func testPanelVisibilityCountsChangesOnly() async throws {
        let transport = RecordingAnalyticsTransport()
        let service = try makeService(transport: transport)

        service.recordPanelVisibility(false) // stashed at launch: not counted
        service.recordPanelVisibility(false)
        service.recordPanelVisibility(true)
        service.recordPanelVisibility(true)
        service.recordPanelVisibility(false)
        await service.flush()

        let batch = try XCTUnwrap(transport.jsonBodies.first?["batch"] as? [[String: Any]])
        XCTAssertEqual(batch.map { $0["event"] as? String }, ["panel_shown", "panel_hidden"])
    }

    func testUncleanExitIsReportedOnNextLaunch() async throws {
        let monitorDefaults = try makeDefaults()
        let transport = RecordingAnalyticsTransport()

        let firstRun = try makeService(transport: transport, monitorDefaults: monitorDefaults)
        firstRun.applicationDidFinishLaunching()
        await firstRun.flush()
        // No prepareForTermination: the run "crashed".

        let secondRun = try makeService(transport: transport, monitorDefaults: monitorDefaults)
        secondRun.applicationDidFinishLaunching()
        await secondRun.prepareForTermination()

        let thirdRun = try makeService(transport: transport, monitorDefaults: monitorDefaults)
        thirdRun.applicationDidFinishLaunching()
        await thirdRun.flush()

        let events = transport.jsonBodies.flatMap { body in
            (body["batch"] as? [[String: Any]] ?? []).compactMap { $0["event"] as? String }
        }
        XCTAssertEqual(events, ["app_launched", "app_unclean_exit", "app_launched", "app_launched"])
    }

    func testUncleanExitMonitorRoundTrip() throws {
        let monitor = UncleanExitMonitor(defaults: try makeDefaults())
        XCTAssertNil(monitor.beginRun(version: "0.1.5"))
        XCTAssertEqual(monitor.beginRun(version: "0.1.6"), "0.1.5")
        monitor.endRun()
        XCTAssertNil(monitor.beginRun(version: "0.1.6"))
    }

    private func makeService(
        transport: RecordingAnalyticsTransport,
        defaults: UserDefaults? = nil,
        monitorDefaults: UserDefaults? = nil,
        maxBatchSize: Int = 20,
        maxQueuedEvents: Int = 200
    ) throws -> AnalyticsService {
        AnalyticsService(
            configuration: configuration,
            context: context,
            preferences: AnalyticsPreferenceStore(defaults: try defaults ?? makeDefaults()),
            uncleanExitMonitor: UncleanExitMonitor(defaults: try monitorDefaults ?? makeDefaults()),
            transport: transport,
            flushDelay: .seconds(3600),
            maxBatchSize: maxBatchSize,
            maxQueuedEvents: maxQueuedEvents
        )
    }

    private func makeDefaults() throws -> UserDefaults {
        let suiteName = "AnalyticsServiceTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            throw XCTSkip("Could not create isolated UserDefaults suite")
        }
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }
}

@MainActor
private final class RecordingAnalyticsTransport: AnalyticsTransporting {
    var bodies: [Data] = []
    var urls: [URL] = []
    var failuresRemaining = 0

    var jsonBodies: [[String: Any]] {
        bodies.compactMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    func send(_ body: Data, to url: URL) async throws {
        if failuresRemaining > 0 {
            failuresRemaining -= 1
            throw AnalyticsTransportError.unexpectedStatus(503)
        }
        bodies.append(body)
        urls.append(url)
    }
}
