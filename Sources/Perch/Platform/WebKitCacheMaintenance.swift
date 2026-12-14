import Foundation
import OSLog
import WebKit

/// Policy governing periodic pruning of WebKit's HTTP disk cache
/// (`Caches/<bundleID>/WebKit/NetworkCache`).
///
/// Notion already caches its application bundle in ServiceWorker `CacheStorage`
/// and offline page data in `IndexedDB` under `WKWebsiteDataStore.default()`.
/// Over weeks of deploys, WebKit's separate HTTP `NetworkCache` accumulates
/// hundreds of megabytes of stale hashed assets that duplicate `CacheStorage`
/// and increase disk I/O on wake.
///
/// Only `WKWebsiteDataTypeDiskCache` is ever cleared; cookies, `IndexedDB`,
/// `LocalStorage`, and ServiceWorker registrations remain untouched.
struct WebKitCacheMaintenancePolicy: Equatable, Sendable {
    /// Prune the WebKit HTTP disk cache once `NetworkCache` grows past 128 MB.
    static let defaultDiskCacheHighWaterBytes: UInt64 = 128 * 1024 * 1024

    /// Run at most once per 24 hours so repeated launches do not repeatedly scan
    /// the cache directory.
    static let defaultMinimumMaintenanceInterval: TimeInterval = 24 * 60 * 60

    /// The exact set of WebKit website data types safe to prune without
    /// disrupting Notion authentication or offline page storage.
    static let safeRemovableDataTypes: Set<String> = [
        WKWebsiteDataTypeDiskCache,
    ]

    let diskCacheHighWaterBytes: UInt64
    let minimumMaintenanceInterval: TimeInterval

    init(
        diskCacheHighWaterBytes: UInt64 = WebKitCacheMaintenancePolicy.defaultDiskCacheHighWaterBytes,
        minimumMaintenanceInterval: TimeInterval = WebKitCacheMaintenancePolicy.defaultMinimumMaintenanceInterval
    ) {
        self.diskCacheHighWaterBytes = diskCacheHighWaterBytes
        self.minimumMaintenanceInterval = minimumMaintenanceInterval
    }
}

enum WebKitCacheMaintenanceOutcome: Equatable, Sendable {
    case skippedOffline
    case skippedThrottle
    case belowThreshold(bytes: UInt64)
    case prunedDiskCache(previousBytes: UInt64)
}

/// Audits and bounds `Caches/<bundleID>/WebKit/NetworkCache` growth off the
/// critical launch path while preserving `WKWebsiteDataStore.default()`
/// authentication and offline databases.
@MainActor
final class WebKitCacheMaintenance {
    typealias DiskCacheSizeMeasurer = @MainActor () async -> UInt64
    typealias DiskCacheClearer = @MainActor () async -> Void

    static let lastCheckDefaultsKey = "com.fantomsuj.Perch.webKitDiskCacheLastCheckDate"

    private static let logger = Logger(
        subsystem: "com.fantomsuj.Perch",
        category: "webkit-cache"
    )

    private let policy: WebKitCacheMaintenancePolicy
    private let userDefaults: UserDefaults
    private let now: @MainActor () -> Date
    private let isOnline: @MainActor () -> Bool
    private let measureDiskCacheBytes: DiskCacheSizeMeasurer
    private let clearDiskCache: DiskCacheClearer

    init(
        policy: WebKitCacheMaintenancePolicy = WebKitCacheMaintenancePolicy(),
        userDefaults: UserDefaults = .standard,
        now: @escaping @MainActor () -> Date = { Date() },
        isOnline: @escaping @MainActor () -> Bool = { true },
        measureDiskCacheBytes: @escaping DiskCacheSizeMeasurer = {
            await WebKitCacheMaintenance.measureDefaultNetworkCacheBytes()
        },
        clearDiskCache: @escaping DiskCacheClearer = {
            await WKWebsiteDataStore.default().removeData(
                ofTypes: WebKitCacheMaintenancePolicy.safeRemovableDataTypes,
                modifiedSince: .distantPast
            )
        }
    ) {
        self.policy = policy
        self.userDefaults = userDefaults
        self.now = now
        self.isOnline = isOnline
        self.measureDiskCacheBytes = measureDiskCacheBytes
        self.clearDiskCache = clearDiskCache
    }

    @discardableResult
    func runIfNeeded() async -> WebKitCacheMaintenanceOutcome {
        guard isOnline() else {
            Self.logger.debug("Skipping WebKit NetworkCache maintenance while offline")
            return .skippedOffline
        }

        let currentDate = now()
        if let lastCheck = userDefaults.object(forKey: Self.lastCheckDefaultsKey) as? Date,
           currentDate.timeIntervalSince(lastCheck) < policy.minimumMaintenanceInterval
        {
            return .skippedThrottle
        }

        let cacheBytes = await measureDiskCacheBytes()
        guard !Task.isCancelled else {
            return .belowThreshold(bytes: cacheBytes)
        }

        userDefaults.set(currentDate, forKey: Self.lastCheckDefaultsKey)

        guard cacheBytes > policy.diskCacheHighWaterBytes else {
            Self.logger.debug(
                "WebKit NetworkCache within budget bytes=\(cacheBytes, privacy: .public)"
            )
            return .belowThreshold(bytes: cacheBytes)
        }

        Self.logger.info(
            "Pruning oversized WebKit HTTP disk cache bytes=\(cacheBytes, privacy: .public) limit=\(self.policy.diskCacheHighWaterBytes, privacy: .public)"
        )
        await clearDiskCache()
        return .prunedDiskCache(previousBytes: cacheBytes)
    }

    /// Returns the URL of `~/Library/Caches/<bundleID>/WebKit/NetworkCache`.
    static func defaultNetworkCacheDirectory(
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        cachesDirectory: URL? = nil
    ) -> URL? {
        let baseCachesDirectory = cachesDirectory
            ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        guard let baseCachesDirectory else { return nil }
        let appFolder: String
        if let bundleIdentifier, !bundleIdentifier.isEmpty {
            appFolder = bundleIdentifier
        } else {
            appFolder = "com.fantomsuj.Perch"
        }
        return baseCachesDirectory
            .appendingPathComponent(appFolder, isDirectory: true)
            .appendingPathComponent("WebKit", isDirectory: true)
            .appendingPathComponent("NetworkCache", isDirectory: true)
    }

    /// Measures total allocated disk bytes under `directory` on a utility thread.
    nonisolated static func directoryAllocatedBytes(at directory: URL) async -> UInt64 {
        await Task.detached(priority: .utility) {
            let fileManager = FileManager.default
            guard fileManager.fileExists(atPath: directory.path) else {
                return UInt64(0)
            }
            let keys: Set<URLResourceKey> = [
                .isRegularFileKey,
                .totalFileAllocatedSizeKey,
                .fileAllocatedSizeKey,
                .fileSizeKey,
            ]
            guard let enumerator = fileManager.enumerator(
                at: directory,
                includingPropertiesForKeys: Array(keys),
                options: [.skipsPackageDescendants]
            ) else {
                return UInt64(0)
            }

            var total: UInt64 = 0
            while let item = enumerator.nextObject() as? URL {
                guard let values = try? item.resourceValues(forKeys: keys),
                      values.isRegularFile == true
                else {
                    continue
                }
                let size = values.totalFileAllocatedSize
                    ?? values.fileAllocatedSize
                    ?? values.fileSize
                    ?? 0
                if size > 0 {
                    total &+= UInt64(size)
                }
            }
            return total
        }.value
    }

    private nonisolated static func measureDefaultNetworkCacheBytes() async -> UInt64 {
        guard let directory = await MainActor.run(body: {
            defaultNetworkCacheDirectory()
        }) else {
            return 0
        }
        return await directoryAllocatedBytes(at: directory)
    }
}
