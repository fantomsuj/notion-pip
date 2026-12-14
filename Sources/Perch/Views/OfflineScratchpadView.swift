import AppKit
import SwiftUI

struct OfflineScratchpadView: View {
    @ObservedObject var controller: OfflineScratchpadController
    var onSwitchToTargetPageID: ((String) -> Void)?
    @FocusState private var isBodyFocused: Bool
    @State private var copiedReceiptVisible = false

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()

            if controller.notes.count > 1 || !controller.sentNotes.isEmpty {
                noteStrip
                Divider()
            }

            if let note = controller.selectedNote {
                targetBar(for: note)
                editorArea(for: note)
                statusLine(for: note)
                Divider()
                footerBar(for: note)
            } else {
                emptyState
            }
        }
        .background(DesignTokens.Colors.background)
        .onAppear {
            if controller.selectedNote?.isSent != true {
                isBodyFocused = true
            }
        }
        .onChange(of: controller.selectedNoteID) { _, _ in
            copiedReceiptVisible = false
            if controller.selectedNote?.isSent != true {
                isBodyFocused = true
            }
        }
        .task(id: copiedReceiptVisible) {
            guard copiedReceiptVisible else { return }
            try? await Task.sleep(for: .milliseconds(1_200))
            guard !Task.isCancelled else { return }
            copiedReceiptVisible = false
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Offline Scratchpad")
    }

    private var headerBar: some View {
        HStack(spacing: DesignTokens.Spacing.control) {
            HStack(spacing: DesignTokens.Spacing.compact) {
                Image(systemName: "square.and.pencil")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(DesignTokens.Colors.action)
                Text("Scratchpad")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(DesignTokens.Colors.primaryText)
            }

            if controller.isNetworkOffline {
                Label("Offline", systemImage: "wifi.slash")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(DesignTokens.Colors.secondaryText)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        DesignTokens.Colors.surface,
                        in: Capsule()
                    )
            } else if controller.pendingCount > 0 {
                Text("\(controller.pendingCount) pending")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(DesignTokens.Colors.action)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        DesignTokens.Colors.action.opacity(0.12),
                        in: Capsule()
                    )
            }

            Spacer()

            Button {
                _ = controller.createNote(persistImmediately: false)
            } label: {
                Image(systemName: "plus")
                    .font(.caption.weight(.semibold))
            }
            .buttonStyle(.borderless)
            .help("New scratchpad note")
            .accessibilityLabel("New scratchpad note")

            Button {
                controller.close()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
            }
            .buttonStyle(.borderless)
            .keyboardShortcut(.cancelAction)
            .help("Close Scratchpad (Esc)")
            .accessibilityLabel("Close Scratchpad")
        }
        .padding(.horizontal, DesignTokens.Spacing.section)
        .padding(.vertical, DesignTokens.Spacing.control)
        .background(.regularMaterial)
    }

    private var noteStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: DesignTokens.Spacing.compact) {
                ForEach(controller.notes) { note in
                    let isSelected = note.id == controller.selectedNoteID
                    Button {
                        controller.selectNote(id: note.id)
                    } label: {
                        HStack(spacing: 4) {
                            if note.isSent {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.green)
                            } else if !note.isEmptyContent {
                                Circle()
                                    .fill(DesignTokens.Colors.action)
                                    .frame(width: 5, height: 5)
                            }
                            Text(note.displayTitle)
                                .font(.caption.weight(isSelected ? .semibold : .regular))
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            isSelected
                                ? DesignTokens.Colors.action.opacity(0.16)
                                : DesignTokens.Colors.surface,
                            in: Capsule()
                        )
                        .overlay {
                            Capsule()
                                .stroke(
                                    isSelected
                                        ? DesignTokens.Colors.action.opacity(0.45)
                                        : DesignTokens.Colors.border.opacity(0.5),
                                    lineWidth: 0.5
                                )
                        }
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(
                        note.isSent
                            ? DesignTokens.Colors.secondaryText
                            : DesignTokens.Colors.primaryText
                    )
                    .contextMenu {
                        if note.isSent {
                            Button("Move Back to Drafts") {
                                controller.restoreSentNote(id: note.id)
                            }
                        }
                        Button("Delete Note", role: .destructive) {
                            controller.deleteNote(id: note.id)
                        }
                    }
                }
            }
            .padding(.horizontal, DesignTokens.Spacing.section)
            .padding(.vertical, 6)
        }
        .background(DesignTokens.Colors.surface.opacity(0.45))
    }

    @ViewBuilder
    private func targetBar(for note: OfflineScratchpadNote) -> some View {
        let activePage = controller.activeNotionPage
        let differsFromActive = note.targetPageID != nil
            && activePage?.pageID != nil
            && note.targetPageID != activePage?.pageID

        if activePage != nil || note.targetPageTitle != nil {
            HStack(spacing: DesignTokens.Spacing.compact) {
                Image(systemName: "doc.text")
                    .font(.caption2)
                    .foregroundStyle(DesignTokens.Colors.secondaryText)
                if let activePage {
                    let activeTitle = activePage.displayTitle ?? "Notion page"
                    Text("Inserts into \(activeTitle)")
                        .font(.caption)
                        .foregroundStyle(DesignTokens.Colors.secondaryText)
                        .lineLimit(1)
                } else if let targetTitle = note.targetPageTitle {
                    Text("Captured for \(targetTitle)")
                        .font(.caption)
                        .foregroundStyle(DesignTokens.Colors.secondaryText)
                        .lineLimit(1)
                }
                Spacer()
                if differsFromActive,
                   let targetPageID = note.targetPageID,
                   let onSwitchToTargetPageID
                {
                    Button("Switch to \(note.targetPageTitle ?? "original page")") {
                        onSwitchToTargetPageID(targetPageID)
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                    .lineLimit(1)
                }
            }
            .padding(.horizontal, DesignTokens.Spacing.section)
            .padding(.top, DesignTokens.Spacing.control)
        }
    }

    private func editorArea(for note: OfflineScratchpadNote) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.compact) {
            TextField(
                "Optional heading",
                text: Binding(
                    get: { controller.selectedNote?.title ?? "" },
                    set: { controller.updateSelectedNote(title: $0) }
                )
            )
            .textFieldStyle(.plain)
            .font(.headline)
            .disabled(note.isSent)
            .accessibilityLabel("Scratchpad note title")

            ZStack(alignment: .topLeading) {
                if note.body.isEmpty {
                    Text(
                        note.isSent
                            ? "This note was inserted into Notion."
                            : "Jot notes offline — Markdown supported. Press ⌘↩ to insert into Notion when back online."
                    )
                    .font(.body)
                    .foregroundStyle(DesignTokens.Colors.secondaryText.opacity(0.8))
                    .padding(.top, 2)
                    .padding(.leading, 5)
                    .allowsHitTesting(false)
                }

                TextEditor(
                    text: Binding(
                        get: { controller.selectedNote?.body ?? "" },
                        set: { controller.updateSelectedNote(body: $0) }
                    )
                )
                .font(.body)
                .scrollContentBackground(.hidden)
                .focused($isBodyFocused)
                .disabled(note.isSent)
                .accessibilityLabel("Scratchpad note body")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(.horizontal, DesignTokens.Spacing.section)
        .padding(.vertical, DesignTokens.Spacing.control)
    }

    @ViewBuilder
    private func statusLine(for note: OfflineScratchpadNote) -> some View {
        HStack(spacing: DesignTokens.Spacing.compact) {
            if let saveError = controller.saveErrorMessage {
                Label(saveError, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(DesignTokens.Colors.error)
            } else {
                switch controller.deliveryState {
                case .sending:
                    ProgressView()
                        .controlSize(.mini)
                    Text("Inserting into Notion…")
                        .font(.caption)
                        .foregroundStyle(DesignTokens.Colors.secondaryText)
                case .sent:
                    Label("Inserted into Notion", systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                case let .failed(message):
                    Label(message, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(DesignTokens.Colors.error)
                        .fixedSize(horizontal: false, vertical: true)
                case .idle:
                    if note.isSent, let sentAt = note.sentAt {
                        Label(
                            "Sent \(sentAt.formatted(.relative(presentation: .named))) · Kept for 24h",
                            systemImage: "checkmark.circle"
                        )
                        .font(.caption)
                        .foregroundStyle(DesignTokens.Colors.secondaryText)
                    } else if copiedReceiptVisible {
                        Label("Copied Markdown", systemImage: "checkmark")
                            .font(.caption)
                            .foregroundStyle(DesignTokens.Colors.action)
                    } else if !note.isEmptyContent {
                        Label("Saved locally", systemImage: "internaldrive")
                            .font(.caption)
                            .foregroundStyle(DesignTokens.Colors.secondaryText)
                    }
                }
            }
            Spacer()
        }
        .padding(.horizontal, DesignTokens.Spacing.section)
        .padding(.bottom, 6)
    }

    private func footerBar(for note: OfflineScratchpadNote) -> some View {
        HStack(spacing: DesignTokens.Spacing.control) {
            Button {
                controller.copySelectedNoteToPasteboard()
                copiedReceiptVisible = true
            } label: {
                Label("Copy", systemImage: "doc.on.doc")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(note.isEmptyContent)
            .accessibilityLabel("Copy scratchpad note as Markdown")

            Button(role: .destructive) {
                controller.deleteNote(id: note.id)
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .help("Delete note")
            .accessibilityLabel("Delete scratchpad note")

            Spacer()

            if note.isSent {
                Button("Move Back to Drafts") {
                    controller.restoreSentNote(id: note.id)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            } else {
                Button {
                    controller.sendSelectedNoteToNotion()
                } label: {
                    Text(controller.deliveryState == .sending ? "Sending…" : "Send to Notion")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!controller.canSendSelectedNote)
                .keyboardShortcut(.return, modifiers: [.command])
                .help(
                    controller.canSendSelectedNote
                        ? "Insert Markdown into your active Notion page (⌘↩)"
                        : (controller.isNetworkOffline
                            ? "Available once Notion is live and connected"
                            : "Open a live Notion page to insert")
                )
                .accessibilityLabel("Send scratchpad note to Notion")
            }
        }
        .padding(.horizontal, DesignTokens.Spacing.section)
        .padding(.vertical, DesignTokens.Spacing.control)
        .background(.regularMaterial)
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("No scratchpad notes", systemImage: "square.and.pencil")
        } description: {
            Text("Jot notes offline and insert them into Notion when you're back online.")
        } actions: {
            Button("New Note") {
                _ = controller.createNote(persistImmediately: false)
            }
            .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
