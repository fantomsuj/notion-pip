import AppKit
import Combine
import Foundation

@MainActor
protocol OfflineScratchpadInsertionTarget: AnyObject {
    var canAcceptScratchpadInsertion: Bool { get }
    var activePage: NotionPageReference? { get }
    var isNetworkOffline: Bool { get }
    func rememberCurrentEditorCursor(completion: @escaping @MainActor (Bool) -> Void)
    func appendMarkdownToActivePage(
        _ markdown: String,
        completion: @escaping @MainActor (Bool) -> Void
    )
}

typealias OfflineScratchpadDelayScheduler = @MainActor (
    TimeInterval,
    @escaping @MainActor () -> Void
) -> AnyCancellable

@MainActor
final class OfflineScratchpadController: ObservableObject {
    enum DeliveryState: Equatable {
        case idle
        case sending
        case sent(noteID: UUID)
        case failed(String)
    }

    static let defaultAutosaveDelay: TimeInterval = 0.30
    static let defaultSentRetentionInterval: TimeInterval = 24 * 60 * 60
    static let defaultSentReceiptDuration: TimeInterval = 1.6

    @Published private(set) var isPresented = false
    @Published private(set) var notes: [OfflineScratchpadNote] = []
    @Published private(set) var selectedNoteID: UUID?
    @Published private(set) var deliveryState: DeliveryState = .idle
    @Published private(set) var saveErrorMessage: String?
    @Published private(set) var lastSavedAt: Date?

    private let store: any OfflineScratchpadPersisting
    private weak var target: (any OfflineScratchpadInsertionTarget)?
    private let autosaveDelay: TimeInterval
    private let sentRetentionInterval: TimeInterval
    private let sentReceiptDuration: TimeInterval
    private let now: @MainActor () -> Date
    private let scheduleDelay: OfflineScratchpadDelayScheduler

    private var autosaveTimer: AnyCancellable?
    private var sentReceiptTimer: AnyCancellable?
    private var hasUnsavedChanges = false

    init(
        store: (any OfflineScratchpadPersisting)? = nil,
        target: (any OfflineScratchpadInsertionTarget)? = nil,
        autosaveDelay: TimeInterval = OfflineScratchpadController.defaultAutosaveDelay,
        sentRetentionInterval: TimeInterval = OfflineScratchpadController.defaultSentRetentionInterval,
        sentReceiptDuration: TimeInterval = OfflineScratchpadController.defaultSentReceiptDuration,
        now: @escaping @MainActor () -> Date = { Date() },
        scheduleDelay: @escaping OfflineScratchpadDelayScheduler = OfflineScratchpadController.defaultScheduleDelay
    ) {
        self.store = store ?? OfflineScratchpadStore()
        self.target = target
        self.autosaveDelay = max(0, autosaveDelay)
        self.sentRetentionInterval = max(0, sentRetentionInterval)
        self.sentReceiptDuration = max(0, sentReceiptDuration)
        self.now = now
        self.scheduleDelay = scheduleDelay

        let loaded = self.store.load()
        notes = Self.sortedNotes(Self.pruneExpiredSentNotes(loaded.notes, now: now(), retention: self.sentRetentionInterval))
        if let savedSelection = loaded.selectedNoteID,
           notes.contains(where: { $0.id == savedSelection })
        {
            selectedNoteID = savedSelection
        } else {
            selectedNoteID = notes.first(where: { !$0.isSent })?.id ?? notes.first?.id
        }
    }

    func bind(target: any OfflineScratchpadInsertionTarget) {
        self.target = target
    }

    var pendingNotes: [OfflineScratchpadNote] {
        notes.filter { !$0.isSent }
    }

    var sentNotes: [OfflineScratchpadNote] {
        notes.filter(\.isSent)
    }

    /// Count of non-empty unsent notes waiting to be inserted into Notion.
    var pendingCount: Int {
        notes.filter { !$0.isSent && !$0.isEmptyContent }.count
    }

    var selectedNote: OfflineScratchpadNote? {
        guard let selectedNoteID else { return nil }
        return notes.first { $0.id == selectedNoteID }
    }

    var isTargetPageAvailable: Bool {
        target?.canAcceptScratchpadInsertion == true
    }

    var isNetworkOffline: Bool {
        target?.isNetworkOffline == true
    }

    var activeNotionPage: NotionPageReference? {
        target?.activePage
    }

    var canSendSelectedNote: Bool {
        guard deliveryState != .sending,
              let note = selectedNote,
              !note.isSent,
              !note.isEmptyContent
        else {
            return false
        }
        return target?.canAcceptScratchpadInsertion == true
    }

    /// Shows a non-intrusive prompt in the PiP bar when the user is back online
    /// with a live Notion page and has unsent scratchpad notes waiting.
    var showsReadyToSendBanner: Bool {
        !isPresented
            && pendingCount > 0
            && isTargetPageAvailable
            && !isNetworkOffline
    }

    func open(
        creatingNewNote: Bool = false,
        initialTitle: String? = nil,
        initialBody: String? = nil
    ) {
        // Capture any active Notion editor caret before the scratchpad takes focus
        // so sending inserts right where the user was typing.
        target?.rememberCurrentEditorCursor { _ in }
        clearTransientDeliveryFeedback()
        pruneExpiredSentNotesInPlace()

        let hasInitialContent = !(initialTitle ?? "").isEmpty || !(initialBody ?? "").isEmpty
        if creatingNewNote || hasInitialContent {
            _ = createNote(
                title: initialTitle ?? "",
                body: initialBody ?? "",
                persistImmediately: hasInitialContent
            )
        } else if let current = selectedNote, !current.isSent {
            // Keep existing pending selection.
        } else if let firstPending = pendingNotes.first {
            selectedNoteID = firstPending.id
        } else {
            _ = createNote(persistImmediately: false)
        }

        isPresented = true
    }

    func close() {
        guard isPresented else { return }
        flushPendingSave()
        removeEmptyDraftNotes(retainingSelected: false)
        isPresented = false
        clearTransientDeliveryFeedback()
    }

    func toggle() {
        if isPresented {
            close()
        } else {
            open()
        }
    }

    @discardableResult
    func createNote(
        title: String = "",
        body: String = "",
        persistImmediately: Bool = true
    ) -> OfflineScratchpadNote {
        clearTransientDeliveryFeedback()
        let timestamp = now()
        let activePage = target?.activePage
        let note = OfflineScratchpadNote(
            title: title,
            body: body,
            targetPageID: activePage?.pageID,
            targetPageTitle: activePage?.displayTitle,
            createdAt: timestamp,
            updatedAt: timestamp
        )
        notes.insert(note, at: 0)
        notes = Self.sortedNotes(notes)
        selectedNoteID = note.id
        if persistImmediately || !note.isEmptyContent {
            persistNow()
        } else {
            scheduleAutosave()
        }
        return note
    }

    /// Saves assembled Markdown from an Agent Stream directly into the scratchpad
    /// so offline agent output is never lost to stream expiration.
    @discardableResult
    func captureFromAgentStream(label: String, markdown: String) -> OfflineScratchpadNote {
        let trimmed = markdown.trimmingCharacters(in: .whitespacesAndNewlines)
        let note = createNote(
            title: label,
            body: trimmed,
            persistImmediately: true
        )
        isPresented = true
        return note
    }

    func selectNote(id: UUID) {
        guard notes.contains(where: { $0.id == id }) else { return }
        clearTransientDeliveryFeedback()
        selectedNoteID = id
        scheduleAutosave()
    }

    func updateSelectedNote(title: String? = nil, body: String? = nil) {
        guard let selectedNoteID,
              let index = notes.firstIndex(where: { $0.id == selectedNoteID })
        else {
            return
        }
        var updated = notes[index]
        guard !updated.isSent else { return }
        var changed = false
        if let title, updated.title != title {
            updated.title = title
            changed = true
        }
        if let body, updated.body != body {
            updated.body = body
            changed = true
        }
        guard changed else { return }
        updated.updatedAt = now()
        notes[index] = updated
        clearTransientDeliveryFeedback()
        scheduleAutosave()
    }

    func deleteNote(id: UUID) {
        guard let index = notes.firstIndex(where: { $0.id == id }) else { return }
        notes.remove(at: index)
        if selectedNoteID == id {
            selectedNoteID = pendingNotes.first?.id ?? sentNotes.first?.id
        }
        clearTransientDeliveryFeedback()
        persistNow()
    }

    func restoreSentNote(id: UUID) {
        guard let index = notes.firstIndex(where: { $0.id == id }) else { return }
        var note = notes[index]
        guard note.isSent else { return }
        note.sentAt = nil
        note.updatedAt = now()
        notes[index] = note
        notes = Self.sortedNotes(notes)
        selectedNoteID = note.id
        clearTransientDeliveryFeedback()
        persistNow()
    }

    func sendSelectedNoteToNotion() {
        guard deliveryState != .sending,
              let note = selectedNote,
              !note.isSent,
              !note.isEmptyContent
        else {
            return
        }
        let markdown = note.formattedMarkdownForInsertion
        guard !markdown.isEmpty else { return }

        guard let target, target.canAcceptScratchpadInsertion else {
            deliveryState = .failed(
                isNetworkOffline
                    ? "You're offline. Copy Markdown now, or send once Notion reconnects."
                    : "Open a live Notion page to insert this note, or copy it as Markdown."
            )
            return
        }

        let noteID = note.id
        deliveryState = .sending
        flushPendingSave()

        target.appendMarkdownToActivePage(markdown) { [weak self] inserted in
            guard let self, self.deliveryState == .sending else { return }
            if inserted {
                self.markNoteSent(id: noteID)
            } else {
                self.deliveryState = .failed(
                    "Couldn't insert into Notion. Click into your page and try again, or copy Markdown."
                )
            }
        }
    }

    func copySelectedNoteToPasteboard(pasteboard: NSPasteboard = .general) {
        guard let note = selectedNote else { return }
        let markdown = note.formattedMarkdownForInsertion
        guard !markdown.isEmpty else { return }
        pasteboard.clearContents()
        pasteboard.setString(markdown, forType: .string)
    }

    func flushPendingSave() {
        autosaveTimer?.cancel()
        autosaveTimer = nil
        pruneExpiredSentNotesInPlace()
        guard hasUnsavedChanges else { return }
        persistNow()
    }

    // MARK: - Private

    private func markNoteSent(id: UUID) {
        guard let index = notes.firstIndex(where: { $0.id == id }) else {
            deliveryState = .idle
            return
        }
        let timestamp = now()
        notes[index].sentAt = timestamp
        notes[index].updatedAt = timestamp
        notes = Self.sortedNotes(notes)
        persistNow()

        deliveryState = .sent(noteID: id)
        sentReceiptTimer?.cancel()
        sentReceiptTimer = scheduleDelay(sentReceiptDuration) { [weak self] in
            guard let self else { return }
            self.sentReceiptTimer = nil
            if case .sent(let sentID) = self.deliveryState, sentID == id {
                self.deliveryState = .idle
                if let nextPending = self.pendingNotes.first(where: { !$0.isEmptyContent }) {
                    self.selectedNoteID = nextPending.id
                } else if self.isPresented {
                    self.isPresented = false
                }
            }
        }
    }

    private func removeEmptyDraftNotes(retainingSelected: Bool) {
        let beforeCount = notes.count
        notes.removeAll { note in
            !note.isSent
                && note.isEmptyContent
                && (!retainingSelected || note.id != selectedNoteID)
        }
        if let selectedNoteID, !notes.contains(where: { $0.id == selectedNoteID }) {
            self.selectedNoteID = pendingNotes.first?.id ?? sentNotes.first?.id
        }
        if notes.count != beforeCount {
            persistNow()
        }
    }

    private func pruneExpiredSentNotesInPlace() {
        let pruned = Self.pruneExpiredSentNotes(
            notes,
            now: now(),
            retention: sentRetentionInterval
        )
        if pruned.count != notes.count {
            notes = pruned
            if let selectedNoteID, !notes.contains(where: { $0.id == selectedNoteID }) {
                self.selectedNoteID = pendingNotes.first?.id ?? sentNotes.first?.id
            }
            hasUnsavedChanges = true
        }
    }

    private func scheduleAutosave() {
        hasUnsavedChanges = true
        autosaveTimer?.cancel()
        guard autosaveDelay > 0 else {
            persistNow()
            return
        }
        autosaveTimer = scheduleDelay(autosaveDelay) { [weak self] in
            guard let self else { return }
            self.autosaveTimer = nil
            self.persistNow()
        }
    }

    private func persistNow() {
        autosaveTimer?.cancel()
        autosaveTimer = nil
        let notesToPersist = notes.filter { !$0.isEmptyContent }
        let persistedSelection: UUID? =
            selectedNoteID.flatMap { id in
                notesToPersist.contains(where: { $0.id == id }) ? id : nil
            }
        let document = OfflineScratchpadDocument(
            notes: notesToPersist,
            selectedNoteID: persistedSelection
        )
        do {
            try store.save(document)
            hasUnsavedChanges = false
            saveErrorMessage = nil
            lastSavedAt = now()
        } catch {
            saveErrorMessage = "Couldn't save scratchpad locally."
        }
    }

    private func clearTransientDeliveryFeedback() {
        sentReceiptTimer?.cancel()
        sentReceiptTimer = nil
        if deliveryState != .sending {
            deliveryState = .idle
        }
    }

    private static func sortedNotes(
        _ input: [OfflineScratchpadNote]
    ) -> [OfflineScratchpadNote] {
        input.sorted { lhs, rhs in
            if lhs.isSent != rhs.isSent {
                return !lhs.isSent
            }
            if lhs.updatedAt != rhs.updatedAt {
                return lhs.updatedAt > rhs.updatedAt
            }
            return lhs.createdAt > rhs.createdAt
        }
    }

    private static func pruneExpiredSentNotes(
        _ input: [OfflineScratchpadNote],
        now: Date,
        retention: TimeInterval
    ) -> [OfflineScratchpadNote] {
        input.filter { note in
            guard let sentAt = note.sentAt else { return true }
            return now.timeIntervalSince(sentAt) <= retention
        }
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
}
