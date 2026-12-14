import Foundation
import os
@testable import Perch
import WebKit
import XCTest

@MainActor
final class WebKitCacheMaintenanceTests: XCTestCase {
    func testSafeRemovableDataTypesOnlyIncludesDiskCache() {
        let types = WebKitCacheMaintenancePolicy.safeRemovableDataTypes
        XCTAssertEqual(types, [WKWebsiteDataTypeDiskCache])
        XCTAssertFalse(types.contains(WKWebsiteDataTypeCookies))
        XCTAssertFalse(types.contains(WKWebsiteDataTypeIndexedDBDatabases))
        XCTAssertFalse(types.contains(WKWebsiteDataTypeLocalStorage))
        XCTAssertFalse(types.contains(WKWebsiteDataTypeServiceWorkerRegistrations))
        XCTAssertFalse(types.contains(WKWebsiteDataTypeFetchCache))
    }

    func testRunIfNeededSkipsPruningWhenDiskCacheIsWithinBudget() async throws {
        let suiteName = "WebKitCacheMaintenanceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var clearCalls = 0
        let maintenance = WebKitCacheMaintenance(
            policy: WebKitCacheMaintenancePolicy(
                diskCacheHighWaterBytes: 128 * 1024 * 1024,
                minimumMaintenanceInterval: 24 * 60 * 60
            ),
            userDefaults: defaults,
            now: { Date(timeIntervalSince1970: 1_000_000) },
            measureDiskCacheBytes: { 64 * 1024 * 1024 },
            clearDiskCache: { clearCalls += 1 }
        )

        let outcome = await maintenance.runIfNeeded()

        XCTAssertEqual(outcome, .belowThreshold(bytes: 64 * 1024 * 1024))
        XCTAssertEqual(clearCalls, 0)
        XCTAssertEqual(
            defaults.object(forKey: WebKitCacheMaintenance.lastCheckDefaultsKey) as? Date,
            Date(timeIntervalSince1970: 1_000_000)
        )
    }

    func testRunIfNeededPrunesWhenAboveBudgetAndThrottlesSubsequentChecks() async throws {
        let suiteName = "WebKitCacheMaintenanceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var currentDate = Date(timeIntervalSince1970: 2_000_000)
        let measuredBytes = OSAllocatedUnfairLock<UInt64>(initialState: 346 * 1024 * 1024)
        let clearCalls = OSAllocatedUnfairLock(initialState: 0)
        let maintenance = WebKitCacheMaintenance(
            policy: WebKitCacheMaintenancePolicy(
                diskCacheHighWaterBytes: 128 * 1024 * 1024,
                minimumMaintenanceInterval: 24 * 60 * 60
            ),
            userDefaults: defaults,
            now: { currentDate },
            measureDiskCacheBytes: { measuredBytes.withLock { $0 } },
            clearDiskCache: { clearCalls.withLock { $0 += 1 } }
        )

        let first = await maintenance.runIfNeeded()
        XCTAssertEqual(first, .prunedDiskCache(previousBytes: 346 * 1024 * 1024))
        XCTAssertEqual(clearCalls.withLock { $0 }, 1)

        // Advance by 12 hours: should be throttled.
        currentDate = currentDate.addingTimeInterval(12 * 60 * 60)
        let second = await maintenance.runIfNeeded()
        XCTAssertEqual(second, .skippedThrottle)
        XCTAssertEqual(clearCalls.withLock { $0 }, 1)

        // Advance past 24 hours with reduced cache size: measures again, skips pruning.
        currentDate = currentDate.addingTimeInterval(13 * 60 * 60)
        measuredBytes.withLock { $0 = 12 * 1024 * 1024 }
        let third = await maintenance.runIfNeeded()
        XCTAssertEqual(third, .belowThreshold(bytes: 12 * 1024 * 1024))
        XCTAssertEqual(clearCalls.withLock { $0 }, 1)
    }

    func testDirectoryAllocatedBytesMeasuresFilesAndHandlesMissingDirectory() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("WebKitCacheMaintenanceTests-\(UUID().uuidString)", isDirectory: true)
        let missingBytes = await WebKitCacheMaintenance.directoryAllocatedBytes(at: tempDir)
        XCTAssertEqual(missingBytes, 0)

        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let nested = tempDir.appendingPathComponent("Version 17", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let fileURL = nested.appendingPathComponent("record.bin")
        try Data(repeating: 0xAB, count: 8_192).write(to: fileURL)

        let measured = await WebKitCacheMaintenance.directoryAllocatedBytes(at: tempDir)
        XCTAssertGreaterThanOrEqual(measured, 8_192)
    }

    func testRunIfNeededSkipsWithoutAdvancingThrottleWhenOffline() async throws {
        let suiteName = "WebKitCacheMaintenanceTests.Offline.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let isOnlineFlag = OSAllocatedUnfairLock(initialState: false)
        let measureCalls = OSAllocatedUnfairLock(initialState: 0)
        let clearCalls = OSAllocatedUnfairLock(initialState: 0)
        let maintenance = WebKitCacheMaintenance(
            policy: WebKitCacheMaintenancePolicy(
                diskCacheHighWaterBytes: 128 * 1024 * 1024,
                minimumMaintenanceInterval: 24 * 60 * 60
            ),
            userDefaults: defaults,
            now: { Date(timeIntervalSince1970: 3_000_000) },
            isOnline: { isOnlineFlag.withLock { $0 } },
            measureDiskCacheBytes: {
                measureCalls.withLock { $0 += 1 }
                return 256 * 1024 * 1024
            },
            clearDiskCache: { clearCalls.withLock { $0 += 1 } }
        )

        let offlineOutcome = await maintenance.runIfNeeded()
        XCTAssertEqual(offlineOutcome, .skippedOffline)
        XCTAssertEqual(measureCalls.withLock { $0 }, 0)
        XCTAssertEqual(clearCalls.withLock { $0 }, 0)
        XCTAssertNil(defaults.object(forKey: WebKitCacheMaintenance.lastCheckDefaultsKey))

        // Once back online, maintenance runs immediately without being throttled.
        isOnlineFlag.withLock { $0 = true }
        let onlineOutcome = await maintenance.runIfNeeded()
        XCTAssertEqual(onlineOutcome, .prunedDiskCache(previousBytes: 256 * 1024 * 1024))
        XCTAssertEqual(measureCalls.withLock { $0 }, 1)
        XCTAssertEqual(clearCalls.withLock { $0 }, 1)
    }
}
