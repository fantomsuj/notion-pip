import AppKit
import Combine
import Foundation
@testable import Perch
import XCTest

@MainActor
final class OfflineScratchpadTests: XCTestCase {
    private func makeTempFileURL() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("OfflineScratchpadTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return dir.appendingPathComponent(OfflineScratchpadStore.defaultFilename)
    }

    private func makePage(
        id: String = "0123456789abcdef0123456789abcdef",
        title: String = "Roadmap"
    ) throws -> NotionPageReference {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "www.notion.so"
        components.path = "/\(title)-\(id)"
        return try NotionPageReference(
            validating: try XCTUnwrap(components.url)
        ).resolvingDisplayTitle(title)
    }

    // MARK: - Model

    func testNoteDisplayTitleAndMarkdownFormatting() {
        let untitled = OfflineScratchpadNote(title: "   ", body: "\n\t  ")
        XCTAssertTrue(untitled.isEmptyContent)
        XCTAssertEqual(untitled.displayTitle, "Untitled note")
        XCTAssertEqual(untitled.formattedMarkdownForInsertion, "")

        let headingInBody = OfflineScratchpadNote(title: "", body: "## - [ ] Flight thoughts\nSecond line")
        XCTAssertEqual(headingInBody.displayTitle, "Flight thoughts")
        XCTAssertEqual(headingInBody.formattedMarkdownForInsertion, "## - [ ] Flight thoughts\nSecond line")

        let titleAndBody = OfflineScratchpadNote(title: "Sprint Ideas", body: "- Ship offline mode\n- Add tests")
        XCTAssertEqual(titleAndBody.displayTitle, "Sprint Ideas")
        XCTAssertEqual(
            titleAndBody.formattedMarkdownForInsertion,
            "## Sprint Ideas\n\n- Ship offline mode\n- Add tests"
        )

        let titleOnly = OfflineScratchpadNote(title: "Quick reminder", body: "   ")
        XCTAssertFalse(titleOnly.isEmptyContent)
        XCTAssertEqual(titleOnly.formattedMarkdownForInsertion, "Quick reminder")
    }

    // MARK: - Store

    func testStorePersistsAtomicallyWithOwnerOnlyPermissionsAndReloads() throws {
        let fileURL = makeTempFileURL()
        let store = OfflineScratchpadStore(fileURL: fileURL)
        let createdAt = Date(timeIntervalSince1970: 1_700_000_000)
        let note = OfflineScratchpadNote(
            title: "In-flight notes",
            body: "- Keep WebView warm\n- Cache snapshots",
            targetPageID: "0123456789abcdef0123456789abcdef",
            targetPageTitle: "Roadmap",
            createdAt: createdAt
        )
        let doc = OfflineScratchpadDocument(notes: [note], selectedNoteID: note.id)

        try store.save(doc)

        let dirAttrs = try FileManager.default.attributesOfItem(
            atPath: fileURL.deletingLastPathComponent().path
        )
        let fileAttrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        XCTAssertEqual((dirAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        XCTAssertEqual((fileAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        let reloaded = OfflineScratchpadStore(fileURL: fileURL).load()
        XCTAssertEqual(reloaded, doc)
    }

    func testStoreArchivesCorruptFileAndReturnsEmptyDocument() throws {
        let fileURL = makeTempFileURL()
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("{corrupt json".utf8).write(to: fileURL)

        let fixedDate = Date(timeIntervalSince1970: 1_750_000_000)
        let store = OfflineScratchpadStore(fileURL: fileURL, now: { fixedDate })

        let loaded = store.load()
        XCTAssertTrue(loaded.notes.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))

        let backupURL = fileURL
            .deletingLastPathComponent()
            .appendingPathComponent("OfflineScratchpad.corrupt-1750000000.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: backupURL.path))
    }

    // MARK: - Controller

    func testOpenCapturesEditorCursorAutosavesAndCleansUpEmptyDraftsOnClose() throws {
        let store = InMemoryOfflineScratchpadStore()
        let target = FakeScratchpadInsertionTarget(activePage: try makePage())
        var scheduled: [@MainActor () -> Void] = []
        let controller = OfflineScratchpadController(
            store: store,
            target: target,
            autosaveDelay: 0.3,
            scheduleDelay: { _, action in
                scheduled.append(action)
                return AnyCancellable {}
            }
        )

        controller.open()
        XCTAssertTrue(controller.isPresented)
        XCTAssertEqual(target.rememberCursorCalls, 1)
        XCTAssertEqual(controller.notes.count, 1)
        XCTAssertEqual(controller.pendingCount, 0)

        // Closing an untouched empty draft removes it instead of cluttering the list.
        controller.close()
        XCTAssertFalse(controller.isPresented)
        XCTAssertTrue(controller.notes.isEmpty)

        // Writing content debounces save and flushes cleanly.
        controller.open()
        controller.updateSelectedNote(title: "Offline Plan", body: "Ship Tier 3")
        XCTAssertEqual(controller.pendingCount, 1)
        XCTAssertEqual(store.document.notes.count, 0)

        scheduled.last?()
        XCTAssertEqual(store.document.notes.count, 1)
        XCTAssertEqual(store.document.notes[0].title, "Offline Plan")
        XCTAssertEqual(store.document.notes[0].targetPageID, target.activePage?.pageID)
    }

    func testSendToNotionMarksSentAdvancesSelectionAndKeeps24HourSafetyNet() throws {
        let store = InMemoryOfflineScratchpadStore()
        let target = FakeScratchpadInsertionTarget(activePage: try makePage())
        var currentDate = Date(timeIntervalSince1970: 1_700_000_000)
        var scheduled: [(TimeInterval, @MainActor () -> Void)] = []
        let controller = OfflineScratchpadController(
            store: store,
            target: target,
            autosaveDelay: 0,
            sentRetentionInterval: 24 * 60 * 60,
            sentReceiptDuration: 1.6,
            now: { currentDate },
            scheduleDelay: { delay, action in
                scheduled.append((delay, action))
                return AnyCancellable {}
            }
        )

        let first = controller.createNote(title: "First", body: "Body 1")
        currentDate = currentDate.addingTimeInterval(10)
        let second = controller.createNote(title: "Second", body: "Body 2")
        controller.open()
        XCTAssertEqual(controller.selectedNoteID, second.id)
        XCTAssertTrue(controller.canSendSelectedNote)

        controller.sendSelectedNoteToNotion()
        XCTAssertEqual(controller.deliveryState, .sending)
        XCTAssertEqual(target.appendedMarkdown, ["## Second\n\nBody 2"])

        target.completePendingAppend(true)
        XCTAssertEqual(controller.deliveryState, .sent(noteID: second.id))
        XCTAssertEqual(controller.pendingCount, 1)
        XCTAssertEqual(controller.sentNotes.map(\.id), [second.id])

        // Receipt timer finishes -> moves selection to the remaining pending note.
        scheduled.last?.1()
        XCTAssertEqual(controller.deliveryState, .idle)
        XCTAssertEqual(controller.selectedNoteID, first.id)
        XCTAssertTrue(controller.isPresented)

        // Restore sent note back to drafts if user accidentally undid in Notion.
        controller.restoreSentNote(id: second.id)
        XCTAssertEqual(controller.pendingCount, 2)
        XCTAssertEqual(controller.selectedNoteID, second.id)
        XCTAssertTrue(controller.sentNotes.isEmpty)
    }

    func testSendFailurePreservesNoteAndSurfacesActionableError() throws {
        let store = InMemoryOfflineScratchpadStore()
        let target = FakeScratchpadInsertionTarget(activePage: try makePage())
        let controller = OfflineScratchpadController(
            store: store,
            target: target,
            autosaveDelay: 0
        )

        let note = controller.createNote(title: "Important", body: "Do not lose this")
        controller.open()

        // Offline / unavailable target refuses without deleting the note.
        target.canAcceptScratchpadInsertion = false
        target.isNetworkOffline = true
        controller.sendSelectedNoteToNotion()
        guard case .failed = controller.deliveryState else {
            return XCTFail("Expected failure state when target is unavailable")
        }
        XCTAssertEqual(controller.pendingCount, 1)
        XCTAssertEqual(controller.selectedNote?.id, note.id)

        // Target becomes live, but DOM insertion returns false -> note stays unsent.
        target.canAcceptScratchpadInsertion = true
        target.isNetworkOffline = false
        controller.sendSelectedNoteToNotion()
        target.completePendingAppend(false)
        guard case .failed = controller.deliveryState else {
            return XCTFail("Expected failure state when DOM append fails")
        }
        XCTAssertEqual(controller.pendingCount, 1)
        XCTAssertFalse(controller.selectedNote?.isSent ?? true)
    }

    func testExpiredSentNotesArePrunedAfterRetentionWindow() {
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let expiredSent = OfflineScratchpadNote(
            title: "Old Sent",
            body: "Done yesterday",
            createdAt: baseDate.addingTimeInterval(-30 * 60 * 60),
            updatedAt: baseDate.addingTimeInterval(-30 * 60 * 60),
            sentAt: baseDate.addingTimeInterval(-25 * 60 * 60)
        )
        let recentSent = OfflineScratchpadNote(
            title: "Recent Sent",
            body: "Done an hour ago",
            createdAt: baseDate.addingTimeInterval(-2 * 60 * 60),
            updatedAt: baseDate.addingTimeInterval(-1 * 60 * 60),
            sentAt: baseDate.addingTimeInterval(-1 * 60 * 60)
        )
        let pending = OfflineScratchpadNote(
            title: "Still Pending",
            body: "Keep me",
            createdAt: baseDate
        )
        let store = InMemoryOfflineScratchpadStore(
            document: OfflineScratchpadDocument(notes: [expiredSent, recentSent, pending])
        )

        let controller = OfflineScratchpadController(
            store: store,
            autosaveDelay: 0,
            sentRetentionInterval: 24 * 60 * 60,
            now: { baseDate }
        )

        XCTAssertEqual(controller.notes.map(\.id), [pending.id, recentSent.id])
    }

    func testCaptureFromAgentStreamPersistsImmediatelyAndShowsReadyBannerWhenBackOnline() throws {
        let store = InMemoryOfflineScratchpadStore()
        let target = FakeScratchpadInsertionTarget(activePage: try makePage())
        target.canAcceptScratchpadInsertion = false
        target.isNetworkOffline = true

        let controller = OfflineScratchpadController(
            store: store,
            target: target,
            autosaveDelay: 0
        )

        let captured = controller.captureFromAgentStream(
            label: "Claude Summary",
            markdown: "- Bullet 1\n- Bullet 2"
        )
        XCTAssertTrue(controller.isPresented)
        XCTAssertEqual(captured.title, "Claude Summary")
        XCTAssertEqual(store.document.notes.count, 1)
        XCTAssertFalse(controller.showsReadyToSendBanner)

        controller.close()
        XCTAssertFalse(controller.showsReadyToSendBanner)

        // Back online with live page -> banner prompts user to review & send.
        target.isNetworkOffline = false
        target.canAcceptScratchpadInsertion = true
        XCTAssertTrue(controller.showsReadyToSendBanner)
    }

    func testCopySelectedNoteWritesFormattedMarkdownToPasteboard() {
        let store = InMemoryOfflineScratchpadStore()
        let controller = OfflineScratchpadController(store: store, autosaveDelay: 0)
        _ = controller.createNote(title: "Title", body: "Body")

        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        controller.copySelectedNoteToPasteboard(pasteboard: pasteboard)

        XCTAssertEqual(pasteboard.string(forType: .string), "## Title\n\nBody")
    }
}

@MainActor
private final class FakeScratchpadInsertionTarget: OfflineScratchpadInsertionTarget {
    var canAcceptScratchpadInsertion = true
    var activePage: NotionPageReference?
    var isNetworkOffline = false
    private(set) var rememberCursorCalls = 0
    private(set) var appendedMarkdown: [String] = []
    private var pendingAppendCompletion: (@MainActor (Bool) -> Void)?

    init(activePage: NotionPageReference? = nil) {
        self.activePage = activePage
    }

    func rememberCurrentEditorCursor(completion: @escaping @MainActor (Bool) -> Void) {
        rememberCursorCalls += 1
        completion(true)
    }

    func appendMarkdownToActivePage(
        _ markdown: String,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        appendedMarkdown.append(markdown)
        pendingAppendCompletion = completion
    }

    func completePendingAppend(_ success: Bool) {
        let completion = pendingAppendCompletion
        pendingAppendCompletion = nil
        completion?(success)
    }
}
