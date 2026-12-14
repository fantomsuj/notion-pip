import AppKit
@testable import Perch
import XCTest

@MainActor
final class NotionPageSnapshotStoreTests: XCTestCase {
    private func makeTempDirectory() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("NotionPageSnapshotStoreTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return dir
    }

    private func makeImage(color: NSColor = .systemBlue) -> NSImage {
        let image = NSImage(size: NSSize(width: 64, height: 48))
        image.lockFocus()
        color.setFill()
        NSRect(x: 0, y: 0, width: 64, height: 48).fill()
        image.unlockFocus()
        return image
    }

    func testStorePersistsJPEGWithOwnerOnlyPermissionsAndReloadsAcrossInstances() async throws {
        let dir = makeTempDirectory()
        let writer = NotionPageSnapshotStore(directoryURL: dir)
        writer.store(makeImage(color: .systemIndigo), for: "page-alpha")
        await writer.flush()

        let fileURL = try XCTUnwrap(writer.fileURL(for: "page-alpha"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))

        let dirAttrs = try FileManager.default.attributesOfItem(atPath: dir.path)
        let fileAttrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        XCTAssertEqual((dirAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        XCTAssertEqual((fileAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        let reader = NotionPageSnapshotStore(directoryURL: dir)
        let loaded = try XCTUnwrap(reader.image(for: "page-alpha"))
        XCTAssertGreaterThan(loaded.size.width, 0)
        XCTAssertGreaterThan(loaded.size.height, 0)
    }

    func testFileURLSanitizesPathTraversalCharacters() throws {
        let dir = makeTempDirectory()
        let store = NotionPageSnapshotStore(directoryURL: dir)

        let url = try XCTUnwrap(store.fileURL(for: "../secret/page?id=1"))
        XCTAssertEqual(url.deletingLastPathComponent().standardizedFileURL, dir.standardizedFileURL)
        XCTAssertEqual(url.pathExtension, "jpg")
        XCTAssertFalse(url.lastPathComponent.contains(".."))
        XCTAssertNil(store.fileURL(for: ""))
    }

    func testInMemoryLRUCapAndDiskLRUCapTrimOldestEntries() async throws {
        let dir = makeTempDirectory()
        let store = NotionPageSnapshotStore(
            directoryURL: dir,
            maxInMemoryCount: 2,
            maxDiskCount: 3
        )

        for index in 1...4 {
            store.store(makeImage(), for: "page\(index)")
            await store.flush()
            try await Task.sleep(for: .milliseconds(15))
        }

        let files = try FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: nil
        )
        XCTAssertEqual(files.count, 3)
        XCTAssertFalse(files.contains { $0.lastPathComponent == "page1.jpg" })
        XCTAssertTrue(files.contains { $0.lastPathComponent == "page4.jpg" })

        // In-memory cap of 2 means deleting disk files for page2 should still yield nil
        // because only page3 and page4 remain in memory.
        let page2URL = try XCTUnwrap(store.fileURL(for: "page2"))
        try FileManager.default.removeItem(at: page2URL)
        XCTAssertNil(store.image(for: "page2"))
        XCTAssertNotNil(store.image(for: "page4"))
    }

    func testPruneRemovesUnretainedSnapshotsFromMemoryAndDisk() async throws {
        let dir = makeTempDirectory()
        let store = NotionPageSnapshotStore(directoryURL: dir)
        store.store(makeImage(), for: "keep-page")
        store.store(makeImage(), for: "drop-page")
        await store.flush()

        store.prune(retaining: ["KEEP-PAGE"])
        await store.flush()

        XCTAssertNotNil(store.image(for: "keep-page"))
        XCTAssertNil(store.image(for: "drop-page"))
        let keepURL = try XCTUnwrap(store.fileURL(for: "keep-page"))
        let dropURL = try XCTUnwrap(store.fileURL(for: "drop-page"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: keepURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dropURL.path))
    }

    func testPreloadWarmsMemoryCacheFromDiskOffMainThread() async throws {
        let dir = makeTempDirectory()
        let writer = NotionPageSnapshotStore(directoryURL: dir)
        writer.store(makeImage(color: .systemTeal), for: "warm-page")
        await writer.flush()

        let reader = NotionPageSnapshotStore(directoryURL: dir)
        reader.preload(pageID: "warm-page")

        let fileURL = try XCTUnwrap(reader.fileURL(for: "warm-page"))
        // Wait until preload has populated memory cache, then remove the file from disk
        // to prove subsequent `image(for:)` hits memory instead of disk.
        var loadedFromMemory = false
        for _ in 0..<100 {
            try? await Task.sleep(for: .milliseconds(10))
            if FileManager.default.fileExists(atPath: fileURL.path) {
                let probe = reader.image(for: "warm-page")
                if probe != nil {
                    try FileManager.default.removeItem(at: fileURL)
                    loadedFromMemory = reader.image(for: "warm-page") != nil
                    break
                }
            }
        }
        XCTAssertTrue(loadedFromMemory)
    }

    func testSnapshotPreservesCapturedAtInMemoryAndReadsDiskModificationDate() async throws {
        let dir = makeTempDirectory()
        let capturedAt = Date(timeIntervalSince1970: 1_700_000_123)
        let writer = NotionPageSnapshotStore(directoryURL: dir)
        writer.store(makeImage(color: .systemOrange), for: "timestamp-page", capturedAt: capturedAt)

        let inMemory = try XCTUnwrap(writer.snapshot(for: "timestamp-page"))
        XCTAssertEqual(inMemory.capturedAt, capturedAt)

        await writer.flush()

        let reader = NotionPageSnapshotStore(directoryURL: dir)
        let fromDisk = try XCTUnwrap(reader.snapshot(for: "timestamp-page"))
        XCTAssertNotNil(fromDisk.capturedAt)
        XCTAssertGreaterThan(fromDisk.image.size.width, 0)

        let preloader = NotionPageSnapshotStore(directoryURL: dir)
        preloader.preload(pageID: "timestamp-page")
        let fileURL = try XCTUnwrap(preloader.fileURL(for: "timestamp-page"))
        var preloadedDate: Date?
        for _ in 0..<100 {
            try? await Task.sleep(for: .milliseconds(10))
            if let snap = preloader.snapshot(for: "timestamp-page"), snap.capturedAt != nil {
                try? FileManager.default.removeItem(at: fileURL)
                preloadedDate = preloader.snapshot(for: "timestamp-page")?.capturedAt
                break
            }
        }
        XCTAssertNotNil(preloadedDate)
    }
}
