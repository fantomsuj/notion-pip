import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Serializes off-main JPEG encoding and disk persistence for page snapshots so
/// hiding or quitting never blocks `@MainActor` on bitmap compression or I/O.
private actor NotionPageSnapshotDiskStore {
    func writeJPEG(
        cgImage: CGImage,
        to fileURL: URL,
        compressionFactor: CGFloat,
        maxDiskSnapshots: Int
    ) {
        guard let jpegData = Self.encodeJPEG(
            cgImage,
            compressionFactor: compressionFactor
        ) else {
            return
        }
        let directory = fileURL.deletingLastPathComponent()
        let fileManager = FileManager.default
        do {
            try fileManager.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try? fileManager.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: directory.path
            )
            try jpegData.write(to: fileURL, options: .atomic)
            try? fileManager.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: fileURL.path
            )
            trimDiskCacheIfNeeded(in: directory, maxCount: maxDiskSnapshots)
        } catch {
            return
        }
    }

    func readDataWithModificationDate(from fileURL: URL) -> (data: Data, capturedAt: Date?)? {
        guard let data = try? Data(contentsOf: fileURL) else {
            return nil
        }
        let capturedAt = (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]))?
            .contentModificationDate
        return (data, capturedAt)
    }

    func prune(in directory: URL, retainingLowercasedFileNames retained: Set<String>) {
        let fileManager = FileManager.default
        guard let urls = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        for url in urls where url.pathExtension.lowercased() == "jpg" {
            if !retained.contains(url.lastPathComponent.lowercased()) {
                try? fileManager.removeItem(at: url)
            }
        }
    }

    private func trimDiskCacheIfNeeded(in directory: URL, maxCount: Int) {
        guard maxCount > 0 else { return }
        let fileManager = FileManager.default
        guard let urls = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        let snapshots = urls.filter { $0.pathExtension.lowercased() == "jpg" }
        guard snapshots.count > maxCount else { return }

        let sorted = snapshots.sorted { lhs, rhs in
            let leftDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
            let rightDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
            return leftDate > rightDate
        }
        for staleURL in sorted.dropFirst(maxCount) {
            try? fileManager.removeItem(at: staleURL)
        }
    }

    private static func encodeJPEG(
        _ cgImage: CGImage,
        compressionFactor: CGFloat
    ) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: compressionFactor,
        ]
        CGImageDestinationAddImage(destination, cgImage, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            return nil
        }
        return data as Data
    }
}

struct PageBitmapSnapshot {
    let image: NSImage
    let capturedAt: Date?
}

/// Stores compressed bitmap snapshots of recently viewed Notion pages so cold
/// wakes, offline fallbacks, and renderer recoveries can display the last known
/// frame immediately while WebKit boots or waits for connectivity.
@MainActor
final class NotionPageSnapshotStore {
    static let maxInMemorySnapshots = 8
    static let maxDiskSnapshots = 24
    private static let jpegCompressionFactor: CGFloat = 0.72

    private let directoryURL: URL?
    private let maxInMemoryCount: Int
    private let maxDiskCount: Int
    private let diskStore = NotionPageSnapshotDiskStore()
    private var memoryCache: [String: PageBitmapSnapshot] = [:]
    private var insertionOrder: [String] = []
    private var pendingDiskTasks: [UUID: Task<Void, Never>] = [:]
    private var preloadingPageIDs: Set<String> = []

    init(
        directoryURL: URL? = NotionPageSnapshotStore.defaultDirectoryURL(),
        maxInMemoryCount: Int = NotionPageSnapshotStore.maxInMemorySnapshots,
        maxDiskCount: Int = NotionPageSnapshotStore.maxDiskSnapshots
    ) {
        self.directoryURL = directoryURL
        self.maxInMemoryCount = max(1, maxInMemoryCount)
        self.maxDiskCount = max(1, maxDiskCount)
    }

    static func defaultDirectoryURL() -> URL? {
        guard let caches = FileManager.default.urls(
            for: .cachesDirectory,
            in: .userDomainMask
        ).first else {
            return nil
        }
        return caches
            .appendingPathComponent("com.fantomsuj.Perch", isDirectory: true)
            .appendingPathComponent("PageSnapshots", isDirectory: true)
    }

    func snapshot(for pageID: String) -> PageBitmapSnapshot? {
        if let cached = memoryCache[pageID] {
            touch(pageID)
            return cached
        }
        guard let fileURL = fileURL(for: pageID),
              let data = try? Data(contentsOf: fileURL),
              let image = NSImage(data: data)
        else {
            return nil
        }
        let capturedAt = (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]))?
            .contentModificationDate
        let stored = PageBitmapSnapshot(image: image, capturedAt: capturedAt)
        storeInMemory(stored, for: pageID)
        return stored
    }

    func image(for pageID: String) -> NSImage? {
        snapshot(for: pageID)?.image
    }

    /// Warms `memoryCache` from disk off the main thread so a subsequent cold
    /// wake can read the snapshot synchronously without disk I/O.
    func preload(pageID: String) {
        guard memoryCache[pageID] == nil,
              !preloadingPageIDs.contains(pageID),
              let fileURL = fileURL(for: pageID)
        else {
            return
        }
        preloadingPageIDs.insert(pageID)
        let diskStore = self.diskStore
        Task(priority: .utility) { [weak self] in
            let loaded = await diskStore.readDataWithModificationDate(from: fileURL)
            guard let self else { return }
            self.preloadingPageIDs.remove(pageID)
            guard self.memoryCache[pageID] == nil,
                  let loaded,
                  let image = NSImage(data: loaded.data)
            else {
                return
            }
            self.storeInMemory(
                PageBitmapSnapshot(image: image, capturedAt: loaded.capturedAt),
                for: pageID
            )
        }
    }

    func store(_ image: NSImage, for pageID: String, capturedAt: Date = Date()) {
        storeInMemory(PageBitmapSnapshot(image: image, capturedAt: capturedAt), for: pageID)
        guard let fileURL = fileURL(for: pageID),
              let cgImage = Self.makeCGImage(from: image)
        else {
            return
        }
        let diskStore = self.diskStore
        let maxDiskCount = self.maxDiskCount
        enqueueDiskTask {
            await diskStore.writeJPEG(
                cgImage: cgImage,
                to: fileURL,
                compressionFactor: Self.jpegCompressionFactor,
                maxDiskSnapshots: maxDiskCount
            )
        }
    }

    func prune(retaining pageIDs: Set<String>) {
        let retainedLowercased = Set(pageIDs.map { $0.lowercased() })
        insertionOrder.removeAll { !retainedLowercased.contains($0.lowercased()) }
        memoryCache = memoryCache.filter { retainedLowercased.contains($0.key.lowercased()) }

        guard let directoryURL else { return }
        let retainedFileNames = Set(
            pageIDs.compactMap { fileURL(for: $0)?.lastPathComponent.lowercased() }
        )
        let diskStore = self.diskStore
        enqueueDiskTask {
            await diskStore.prune(
                in: directoryURL,
                retainingLowercasedFileNames: retainedFileNames
            )
        }
    }

    /// Waits for any queued background snapshot writes or prunes to complete.
    func flush() async {
        while !pendingDiskTasks.isEmpty {
            let tasks = Array(pendingDiskTasks.values)
            for task in tasks {
                await task.value
            }
        }
    }

    func fileURL(for pageID: String) -> URL? {
        guard let directoryURL else { return nil }
        let sanitized = pageID.unicodeScalars.map { scalar -> Character in
            CharacterSet.alphanumerics.contains(scalar) ? Character(scalar) : "_"
        }
        let name = String(sanitized)
        guard !name.isEmpty else { return nil }
        return directoryURL.appendingPathComponent("\(name).jpg", isDirectory: false)
    }

    private func enqueueDiskTask(_ work: @escaping @Sendable () async -> Void) {
        let taskID = UUID()
        pendingDiskTasks[taskID] = Task(priority: .utility) { [weak self] in
            await work()
            self?.pendingDiskTasks.removeValue(forKey: taskID)
        }
    }

    private func storeInMemory(_ snapshot: PageBitmapSnapshot, for pageID: String) {
        memoryCache[pageID] = snapshot
        touch(pageID)
        while insertionOrder.count > maxInMemoryCount {
            let evicted = insertionOrder.removeFirst()
            memoryCache.removeValue(forKey: evicted)
        }
    }

    private func touch(_ pageID: String) {
        insertionOrder.removeAll { $0 == pageID }
        insertionOrder.append(pageID)
    }

    private static func makeCGImage(from image: NSImage) -> CGImage? {
        var proposedRect = NSRect(origin: .zero, size: image.size)
        return image.cgImage(forProposedRect: &proposedRect, context: nil, hints: nil)
    }
}
