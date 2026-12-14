import Foundation
import OSLog

@MainActor
protocol OfflineScratchpadPersisting: AnyObject {
    func load() -> OfflineScratchpadDocument
    func save(_ document: OfflineScratchpadDocument) throws
}

/// Atomic owner-only JSON store for Perch's Offline Scratchpad.
///
/// Stored independently from SwiftData in `Application Support/com.fantomsuj.Perch`
/// so offline notes remain durable even if the main store enters recovery mode,
/// and never require a SwiftData schema migration.
@MainActor
final class OfflineScratchpadStore: OfflineScratchpadPersisting {
    static let defaultFilename = "OfflineScratchpad.json"

    private static let logger = Logger(
        subsystem: "com.fantomsuj.Perch",
        category: "offline-scratchpad"
    )

    let fileURL: URL
    private let fileManager: FileManager
    private let now: @MainActor () -> Date

    init(
        fileURL: URL? = nil,
        fileManager: FileManager = .default,
        now: @escaping @MainActor () -> Date = { Date() }
    ) {
        self.fileURL = fileURL
            ?? PerchPersistence.storeDirectory(fileManager: fileManager)
                .appendingPathComponent(Self.defaultFilename, isDirectory: false)
        self.fileManager = fileManager
        self.now = now
    }

    func load() -> OfflineScratchpadDocument {
        guard fileManager.fileExists(atPath: fileURL.path) else {
            return OfflineScratchpadDocument()
        }
        do {
            let data = try Data(contentsOf: fileURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(OfflineScratchpadDocument.self, from: data)
        } catch {
            Self.logger.error("Failed to decode offline scratchpad store; preserving corrupt backup")
            archiveCorruptFile()
            return OfflineScratchpadDocument()
        }
    }

    func save(_ document: OfflineScratchpadDocument) throws {
        let directory = fileURL.deletingLastPathComponent()
        try fileManager.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try? fileManager.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: directory.path
        )

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(document)
        try data.write(to: fileURL, options: .atomic)
        try? fileManager.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: fileURL.path
        )
    }

    private func archiveCorruptFile() {
        let timestamp = Int(now().timeIntervalSince1970)
        let backupName = "OfflineScratchpad.corrupt-\(timestamp).json"
        let backupURL = fileURL
            .deletingLastPathComponent()
            .appendingPathComponent(backupName, isDirectory: false)
        do {
            if fileManager.fileExists(atPath: backupURL.path) {
                try fileManager.removeItem(at: backupURL)
            }
            try fileManager.moveItem(at: fileURL, to: backupURL)
        } catch {
            Self.logger.error("Failed to back up corrupt offline scratchpad file")
        }
    }
}

@MainActor
final class InMemoryOfflineScratchpadStore: OfflineScratchpadPersisting {
    var document: OfflineScratchpadDocument
    var saveError: Error?
    private(set) var saveCount = 0

    init(document: OfflineScratchpadDocument = OfflineScratchpadDocument()) {
        self.document = document
    }

    func load() -> OfflineScratchpadDocument {
        document
    }

    func save(_ document: OfflineScratchpadDocument) throws {
        if let saveError {
            throw saveError
        }
        self.document = document
        saveCount += 1
    }
}
