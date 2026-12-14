import Foundation

/// A locally persisted Markdown note captured in Perch's Offline Scratchpad.
///
/// Notes stay durable on disk until the user explicitly sends them into a live
/// Notion page (and are retained briefly after sending as a safety net) or
/// deletes them.
struct OfflineScratchpadNote: Identifiable, Equatable, Codable, Sendable {
    let id: UUID
    var title: String
    var body: String
    var targetPageID: String?
    var targetPageTitle: String?
    let createdAt: Date
    var updatedAt: Date
    var sentAt: Date?

    init(
        id: UUID = UUID(),
        title: String = "",
        body: String = "",
        targetPageID: String? = nil,
        targetPageTitle: String? = nil,
        createdAt: Date = Date(),
        updatedAt: Date? = nil,
        sentAt: Date? = nil
    ) {
        self.id = id
        self.title = title
        self.body = body
        self.targetPageID = targetPageID
        self.targetPageTitle = targetPageTitle
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
        self.sentAt = sentAt
    }

    var isSent: Bool {
        sentAt != nil
    }

    var isEmptyContent: Bool {
        title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var displayTitle: String {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTitle.isEmpty {
            return Self.truncate(trimmedTitle, limit: 48)
        }
        let firstLine = body
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty }
        if let firstLine {
            let cleaned = Self.stripLeadingMarkdownPrefix(firstLine)
            if !cleaned.isEmpty {
                return Self.truncate(cleaned, limit: 48)
            }
        }
        return "Untitled note"
    }

    /// Markdown formatted for pasting into Notion.
    var formattedMarkdownForInsertion: String {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
        switch (trimmedTitle.isEmpty, trimmedBody.isEmpty) {
        case (true, true):
            return ""
        case (false, true):
            return trimmedTitle
        case (true, false):
            return trimmedBody
        case (false, false):
            return "## \(trimmedTitle)\n\n\(trimmedBody)"
        }
    }

    private static func stripLeadingMarkdownPrefix(_ line: String) -> String {
        var result = line
        while result.hasPrefix("#") {
            result.removeFirst()
        }
        result = result.trimmingCharacters(in: .whitespaces)
        for prefix in ["- [ ] ", "- [x] ", "- [X] ", "- ", "* ", "+ ", "> "] {
            if result.hasPrefix(prefix) {
                result.removeFirst(prefix.count)
                break
            }
        }
        return result.trimmingCharacters(in: .whitespaces)
    }

    private static func truncate(_ value: String, limit: Int) -> String {
        guard value.count > limit else { return value }
        let end = value.index(value.startIndex, offsetBy: max(1, limit - 1))
        return "\(value[..<end])…"
    }
}

struct OfflineScratchpadDocument: Equatable, Codable, Sendable {
    static let currentVersion = 1

    let version: Int
    var notes: [OfflineScratchpadNote]
    var selectedNoteID: UUID?

    init(
        version: Int = OfflineScratchpadDocument.currentVersion,
        notes: [OfflineScratchpadNote] = [],
        selectedNoteID: UUID? = nil
    ) {
        self.version = version
        self.notes = notes
        self.selectedNoteID = selectedNoteID
    }
}
