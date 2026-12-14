import AppKit
import SwiftUI

enum PiPTopToolbarPresentation: Equatable {
    case hidden
    case expanded
}

enum FailedLoadBannerAccessibilityChild: Equatable {
    case message(String)
    case retryButton(String)
}

enum FailedLoadBannerAccessibilityChildBehavior: Equatable {
    case contain
    case combine

    var swiftUIValue: AccessibilityChildBehavior {
        switch self {
        case .contain:
            .contain
        case .combine:
            .combine
        }
    }
}

struct EmptyPageChromePresentation: Equatable {
    let title: String
    let description: String
    let actionTitle: String
    let actionAccessibilityLabel: String

    static let missingPage = Self(
        title: "No Notion page is open",
        description: "Open a page from Settings to keep it beside your other work.",
        actionTitle: "Open Settings",
        actionAccessibilityLabel: "Open Settings to choose a Notion page"
    )
}

struct FailedLoadBannerAccessibilityPresentation: Equatable {
    let message: String
    let retryAccessibilityLabel: String
    let childBehavior: FailedLoadBannerAccessibilityChildBehavior

    var children: [FailedLoadBannerAccessibilityChild] {
        [
            .message(message),
            .retryButton(retryAccessibilityLabel),
        ]
    }

    static let failedLoad = Self(
        message: "Notion couldn't load this page.",
        retryAccessibilityLabel: "Retry loading Notion page",
        childBehavior: .contain
    )

    static let customPinnedFailedLoad = Self(
        message: "This page couldn't load.",
        retryAccessibilityLabel: "Retry loading this page",
        childBehavior: .contain
    )
}

enum PiPDestinationChrome: Equatable {
    case notion
    case customPinned

    init(isShowingCustomURL: Bool) {
        self = isShowingCustomURL ? .customPinned : .notion
    }

    var showsNotionPageActions: Bool { self == .notion }

    var showNotionAccessibilityLabel: String { "Show Notion page" }
    var showNotionHelp: String { "Return to your last Notion page" }

    var openInBrowserAccessibilityLabel: String {
        switch self {
        case .notion:
            "Open Notion page in browser"
        case .customPinned:
            "Open this page in the browser"
        }
    }

    var openInBrowserHelp: String {
        switch self {
        case .notion:
            "Open this page in the Notion app and stash Perch"
        case .customPinned:
            "Open this page in your default browser"
        }
    }

    var reloadAccessibilityLabel: String {
        switch self {
        case .notion:
            "Reload current Notion page"
        case .customPinned:
            "Reload current page"
        }
    }

    var reloadHelp: String {
        switch self {
        case .notion:
            "Reload the current Notion page"
        case .customPinned:
            "Reload the current page"
        }
    }

    var offlineMessage: String {
        switch self {
        case .notion:
            "You're offline. Notion will reconnect when the network is available."
        case .customPinned:
            "You're offline. This page will reload when the network is available."
        }
    }

    var failedLoadPresentation: FailedLoadBannerAccessibilityPresentation {
        switch self {
        case .notion:
            .failedLoad
        case .customPinned:
            .customPinnedFailedLoad
        }
    }

    var failedLoadMessage: String { failedLoadPresentation.message }
}

struct PiPChromeView: View {
    static let primaryActionID = AppCommandID.newNotionPage
    static let primaryActionAccessibilityLabel = "New Notion Page"
    static let primaryActionHelp = "Create a new page in Perch"
    static let reloadAccessibilityLabel = "Reload current Notion page"
    static let reloadHelp = "Reload the current Notion page"
    static let stashAccessibilityLabel = "Stash Perch to Side"
    static let stashHelp = "Move Perch to the nearest screen edge"
    static let pageSwitcherAccessibilityLabel = "Search Notion pages"
    static let pageSwitcherHelp = "Open Notion search (⌘K)"
    static let topControlsHeight = TopEdgeTrackpadMoveController.activeHeight
    static let topControlsSpacing = DesignTokens.Spacing.compact
    /// Tall enough to catch the pointer as it approaches the top edge without
    /// covering a large clickable region of the Notion page underneath.
    static let topControlsRevealHeight: CGFloat = 16
    /// The hover strip only covers the top trailing corner, matching the
    /// top-edge move band, so it doesn't sit over Notion's scrollbar or
    /// catch clicks further down the right edge.
    static let topControlsRevealSize = CGSize(
        width: topControlsRevealHeight,
        height: TopEdgeTrackpadMoveController.activeHeight
    )
    static let topControlsHoverOutset: CGFloat = 12

    @ObservedObject var webSession: NotionWebSession
    private let agentStreamController: AgentStreamController
    @ObservedObject private var scratchpadController: OfflineScratchpadController
    private let hasScratchpad: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilitySwitchControlEnabled) private var switchControlEnabled
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @StateObject private var topControlsHover = TopControlsHoverController()
    @State private var reloadFeedbackPending = false
    @State private var reloadSuccessHoldExpiresAt: Date?
    @State private var failedLoadShakeToken = 0
    @State private var zoomIndicatorVisible = false
    let commandModel: AppCommandModel
    let panelSizeController: PanelSizeController?
    let panelPositionController: PanelPositionController?
    let overlayAppearanceController: PanelOverlayAppearanceController?
    let onReloadSavedPin: () -> Void
    let onStash: () -> Void
    let onReturnToNotion: () -> Void
    let onSwitchToPageID: ((String) -> Void)?
    var showsTopControls: Bool {
        Self.shouldShowTopControls(
            isHoveringTopEdge: topControlsHover.isHovering,
            isVoiceOverEnabled: voiceOverEnabled,
            isSwitchControlEnabled: switchControlEnabled,
            isFullKeyboardAccessEnabled: NSApplication.shared.isFullKeyboardAccessEnabled
        )
    }

    static func shouldShowTopControls(
        isHoveringTopEdge: Bool,
        isVoiceOverEnabled: Bool,
        isSwitchControlEnabled: Bool,
        isFullKeyboardAccessEnabled: Bool
    ) -> Bool {
        isHoveringTopEdge
            || isVoiceOverEnabled
            || isSwitchControlEnabled
            || isFullKeyboardAccessEnabled
    }

    static func topControlsReservedHeight(isVisible _: Bool) -> CGFloat {
        0
    }

    static func topToolbarPresentation(
        showsTopControls: Bool
    ) -> PiPTopToolbarPresentation {
        showsTopControls ? .expanded : .hidden
    }

    static func shouldHostNotionWebView(for session: NotionWebSession) -> Bool {
        session.shouldHostWebView
    }

    static func showsColdWakeSnapshot(for session: NotionWebSession) -> Bool {
        session.coldWakeSnapshotImage != nil
    }

    init(
        webSession: NotionWebSession,
        commandModel: AppCommandModel = .noOp,
        panelSizeController: PanelSizeController? = nil,
        panelPositionController: PanelPositionController? = nil,
        overlayAppearanceController: PanelOverlayAppearanceController? = nil,
        agentStreamController: AgentStreamController? = nil,
        scratchpadController: OfflineScratchpadController? = nil,
        onReloadSavedPin: @escaping () -> Void = {},
        onStash: @escaping () -> Void = {},
        onReturnToNotion: @escaping () -> Void = {},
        onSwitchToPageID: ((String) -> Void)? = nil
    ) {
        self.webSession = webSession
        self.commandModel = commandModel
        self.panelSizeController = panelSizeController
        self.panelPositionController = panelPositionController
        self.overlayAppearanceController = overlayAppearanceController
        self.agentStreamController =
            agentStreamController
            ?? AgentStreamController(target: webSession, notifier: AgentStreamNotifierNoOp())
        hasScratchpad = scratchpadController != nil
        self.scratchpadController =
            scratchpadController
            ?? OfflineScratchpadController(
                store: InMemoryOfflineScratchpadStore(),
                target: webSession
            )
        self.onReloadSavedPin = onReloadSavedPin
        self.onStash = onStash
        self.onReturnToNotion = onReturnToNotion
        self.onSwitchToPageID = onSwitchToPageID
    }

    func repinCurrentPage() {
        onReloadSavedPin()
    }

    func openInNotionAndStash() {
        webSession.openInBrowser()
        if destinationChrome == .notion {
            onStash()
        }
    }

    func returnToNotionPage() {
        onReturnToNotion()
    }

    private var destinationChrome: PiPDestinationChrome {
        PiPDestinationChrome(isShowingCustomURL: webSession.isShowingCustomURL)
    }

    func continueLoginInBrowser() {
        webSession.performBrowserLoginAction()
    }

    var body: some View {
        VStack(spacing: 0) {
            if let banner = statusBannerKind {
                statusBanner(banner)
                    .transition(CrossBlurReveal.statusBanner)
                    .errorShake(
                        trigger: failedLoadShakeToken,
                        reducesMotion: reduceMotion
                    )
                    .onAppear {
                        if banner == .failedLoad {
                            failedLoadShakeToken += 1
                        }
                    }
            }

            ZStack {
                if Self.shouldHostNotionWebView(for: webSession),
                    let webView = webSession.webView
                {
                    NotionWebView(
                        webView: webView,
                        pooledWebViews: webSession.pooledWebViews
                    )
                } else if !Self.showsColdWakeSnapshot(for: webSession),
                          webSession.state != .offline
                {
                    let emptyPage = EmptyPageChromePresentation.missingPage
                    ContentUnavailableView {
                        Label(emptyPage.title, systemImage: "doc.text.magnifyingglass")
                    } description: {
                        Text(emptyPage.description)
                    } actions: {
                        Button(emptyPage.actionTitle) {
                            commandModel.perform(.settings)
                        }
                        .accessibilityLabel(emptyPage.actionAccessibilityLabel)
                    }
                }

                if webSession.state == .offline {
                    offlineContentOverlay
                        .transition(.opacity)
                }

                if let snapshotImage = webSession.coldWakeSnapshotImage {
                    Color.clear
                        .overlay(alignment: .topLeading) {
                            Image(nsImage: snapshotImage)
                                .resizable()
                                .interpolation(.high)
                                .aspectRatio(contentMode: .fill)
                        }
                        .clipped()
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                        .transition(.opacity)
                }

                if hasScratchpad, scratchpadController.isPresented {
                    OfflineScratchpadView(
                        controller: scratchpadController,
                        onSwitchToTargetPageID: onSwitchToPageID
                    )
                    .transition(.opacity)
                }
            }
            .animation(
                reduceMotion ? nil : .easeOut(duration: 0.16),
                value: webSession.coldWakeSnapshotImage != nil
            )
            .animation(
                reduceMotion ? nil : .easeInOut(duration: MotionTokens.Duration.quick),
                value: scratchpadController.isPresented
            )
        }
        .background(DesignTokens.Colors.background)
        .disablesAnimationOnColorSchemeChange()
        .overlay(alignment: .bottomLeading) {
            if !scratchpadController.isPresented {
                AgentStreamOverlayView(
                    controller: agentStreamController,
                    onSaveToScratchpad: hasScratchpad
                        ? { label, markdown in
                            _ = scratchpadController.captureFromAgentStream(
                                label: label,
                                markdown: markdown
                            )
                        }
                        : nil
                )
            }
        }
        .overlay(alignment: .bottomTrailing) {
            VStack(alignment: .trailing, spacing: DesignTokens.Spacing.compact) {
                if zoomIndicatorVisible {
                    PiPZoomBadgeView(zoom: webSession.currentPageZoom)
                        .transition(.opacity)
                }
                if let overlayAppearanceController {
                    PiPGhostIndicatorView(controller: overlayAppearanceController)
                }
            }
            .padding(DesignTokens.Spacing.control)
            .animation(
                reduceMotion ? nil : .easeInOut(duration: MotionTokens.Duration.quick),
                value: zoomIndicatorVisible
            )
        }
        .task(id: webSession.zoomFeedbackToken) {
            guard webSession.zoomFeedbackToken > 0 else { return }
            zoomIndicatorVisible = true
            try? await Task.sleep(for: .milliseconds(1_100))
            guard !Task.isCancelled else { return }
            zoomIndicatorVisible = false
        }
        .overlay(alignment: .topTrailing) {
            ZStack(alignment: .topTrailing) {
                Color.clear
                    .frame(
                        width: Self.topControlsRevealSize.width,
                        height: Self.topControlsRevealSize.height
                    )
                    .contentShape(Rectangle())
                    .onHover { isHovering in
                        topControlsHover.setHovering(isHovering)
                    }
                    .accessibilityHidden(true)

                let toolbarPresentation = Self.topToolbarPresentation(
                    showsTopControls: showsTopControls
                )
                if toolbarPresentation != .hidden {
                    topControlsOverlay
                        .transition(CrossBlurReveal.pipChrome)
                }
            }
        }
        .animation(
            StatusBannerMotion.animation(
                isAppearing: hasVisibleStatusBanner,
                reducesMotion: reduceMotion
            ),
            value: statusBannerMotionIdentity
        )
        .animation(
            PiPChromeRevealMotion.animation(
                isAppearing: showsTopControls,
                reducesMotion: reduceMotion
            ),
            value: Self.topToolbarPresentation(
                showsTopControls: showsTopControls
            )
        )
        .onDisappear {
            topControlsHover.cancel()
        }
        .onChange(of: webSession.state) { previousState, currentState in
            if let expiresAt = ReloadIconSwapPolicy.successHoldExpiresAt(
                isPending: reloadFeedbackPending,
                previousState: previousState,
                currentState: currentState,
                reducesMotion: reduceMotion,
                now: Date()
            ) {
                reloadSuccessHoldExpiresAt = expiresAt
            }
            if reloadFeedbackPending,
                ReloadCompletionMotionPolicy.shouldFinishPendingReload(
                    currentState: currentState
                )
            {
                reloadFeedbackPending = false
            }
        }
        .task(id: reloadSuccessHoldExpiresAt) {
            guard let expiresAt = reloadSuccessHoldExpiresAt else { return }
            let remaining = expiresAt.timeIntervalSinceNow
            if remaining > 0 {
                try? await Task.sleep(for: .seconds(remaining))
            }
            guard !Task.isCancelled else { return }
            reloadSuccessHoldExpiresAt = nil
        }
    }

    private var topControlsOverlay: some View {
        VStack(spacing: 0) {
            if let panelPositionController {
                PanelCornerControls(controller: panelPositionController)
            }

            if panelPositionController != nil {
                Divider()
                    .frame(width: 14)
                    .padding(.vertical, DesignTokens.Spacing.compact)
            }
            expandedTopControls
        }
        .padding(DesignTokens.Spacing.compact)
        .frame(width: Self.topControlsHeight)
        .background(
            .regularMaterial,
            in: RoundedRectangle(cornerRadius: DesignTokens.Radius.card)
        )
        .overlay {
            RoundedRectangle(cornerRadius: DesignTokens.Radius.card)
                .stroke(DesignTokens.Colors.border.opacity(0.7), lineWidth: 0.5)
        }
        .shadow(color: .black.opacity(0.12), radius: 3, y: 1)
        .contentShape(Rectangle().inset(by: -Self.topControlsHoverOutset))
        .onHover { isHovering in
            topControlsHover.setHovering(isHovering)
        }
        .accessibilityElement(children: .contain)
    }

    private var expandedTopControls: some View {
        VStack(spacing: Self.topControlsSpacing) {
            if destinationChrome.showsNotionPageActions {
                Button {
                    commandModel.perform(Self.primaryActionID)
                } label: {
                    Image(systemName: "plus")
                        .frame(
                            width: PanelCornerControls.minimumHitTarget,
                            height: PanelCornerControls.minimumHitTarget
                        )
                        .contentShape(Rectangle())
                }
                .chromePressStyle()
                .disabled(!(commandModel.command(for: Self.primaryActionID)?.isEnabled ?? false))
                .accessibilityLabel(Self.primaryActionAccessibilityLabel)
                .help(Self.primaryActionHelp)

                if hasScratchpad {
                    Button {
                        scratchpadController.toggle()
                    } label: {
                        ZStack(alignment: .topTrailing) {
                            Image(systemName: "square.and.pencil")
                                .frame(
                                    width: PanelCornerControls.minimumHitTarget,
                                    height: PanelCornerControls.minimumHitTarget
                                )
                                .contentShape(Rectangle())
                            if scratchpadController.pendingCount > 0 {
                                Circle()
                                    .fill(DesignTokens.Colors.action)
                                    .frame(width: 6, height: 6)
                                    .offset(x: -4, y: 4)
                            }
                        }
                    }
                    .chromePressStyle()
                    .foregroundStyle(
                        scratchpadController.isPresented
                            ? DesignTokens.Colors.action
                            : DesignTokens.Colors.primaryText
                    )
                    .accessibilityLabel("Offline Scratchpad")
                    .help("Open Offline Scratchpad (⇧⌘N)")
                }

                Button {
                    webSession.presentCommandPalette()
                } label: {
                    Image(systemName: "book")
                        .frame(
                            width: PanelCornerControls.minimumHitTarget,
                            height: PanelCornerControls.minimumHitTarget
                        )
                        .contentShape(Rectangle())
                }
                .chromePressStyle()
                .accessibilityLabel(Self.pageSwitcherAccessibilityLabel)
                .help(Self.pageSwitcherHelp)
            } else {
                Button(action: returnToNotionPage) {
                    NotionToolbarMark()
                        .frame(
                            width: PanelCornerControls.minimumHitTarget,
                            height: PanelCornerControls.minimumHitTarget
                        )
                        .contentShape(Rectangle())
                }
                .chromePressStyle()
                .accessibilityLabel(destinationChrome.showNotionAccessibilityLabel)
                .help(destinationChrome.showNotionHelp)
            }

            Button {
                reloadFeedbackPending = true
                repinCurrentPage()
            } label: {
                ReloadGlyphView(glyph: reloadGlyph)
            }
            .chromePressStyle()
            .accessibilityLabel(reloadControlAccessibilityLabel)
            .help(destinationChrome.reloadHelp)

            Button(action: openInNotionAndStash) {
                if destinationChrome.showsNotionPageActions {
                    NotionToolbarMark()
                        .frame(
                            width: PanelCornerControls.minimumHitTarget,
                            height: PanelCornerControls.minimumHitTarget
                        )
                        .contentShape(Rectangle())
                } else {
                    Image(systemName: "globe")
                        .frame(
                            width: PanelCornerControls.minimumHitTarget,
                            height: PanelCornerControls.minimumHitTarget
                        )
                        .contentShape(Rectangle())
                }
            }
            .chromePressStyle()
            .accessibilityLabel(destinationChrome.openInBrowserAccessibilityLabel)
            .help(destinationChrome.openInBrowserHelp)

            if let overlayAppearanceController {
                PiPGhostModeToolbarButton(controller: overlayAppearanceController)
            }

            PiPAppCommandMenu(
                commandModel: commandModel,
                panelSizeController: panelSizeController,
                overlayAppearanceController: overlayAppearanceController
            )

            Button(action: onStash) {
                ToolbarMotionIcon(
                    style: .stash,
                    systemImage: "arrow.down.right.and.arrow.up.left"
                )
            }
            .chromePressStyle()
            .accessibilityLabel(Self.stashAccessibilityLabel)
            .help(Self.stashHelp)
        }
    }

    private var statusBannerKind: PiPStatusBannerKind? {
        PiPStatusBannerKind(
            sessionState: webSession.state,
            browserLogin: NotionBrowserLoginPresentation(
                state: webSession.browserLoginState
            ),
            isNetworkOffline: webSession.isNetworkOffline,
            offlineReloadConfirmationPending: webSession.offlineReloadConfirmationPending,
            readyScratchpadNoteCount: hasScratchpad && scratchpadController.showsReadyToSendBanner
                ? scratchpadController.pendingCount
                : 0
        )
    }

    private var hasVisibleStatusBanner: Bool {
        statusBannerKind != nil
    }

    private var statusBannerMotionIdentity: String {
        switch statusBannerKind {
        case let .browserLogin(presentation):
            return "login:\(presentation.message)"
        case .offlineReloadGuard:
            return "offlineReloadGuard"
        case .offline:
            return "offline"
        case .offlineLive:
            return "offlineLive"
        case let .scratchpadReady(count):
            return "scratchpadReady:\(count)"
        case .failedLoad:
            return "failed"
        case nil:
            return "none"
        }
    }

    @ViewBuilder
    private var offlineContentOverlay: some View {
        if let snapshot = webSession.offlineSnapshot {
            ZStack(alignment: .bottomLeading) {
                Color.clear
                    .overlay(alignment: .topLeading) {
                        Image(nsImage: snapshot.image)
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(contentMode: .fill)
                    }
                    .clipped()
                    .allowsHitTesting(false)

                HStack(spacing: DesignTokens.Spacing.compact) {
                    Image(systemName: "photo")
                        .font(.caption2)
                        .foregroundStyle(DesignTokens.Colors.secondaryText)
                    if let capturedAt = snapshot.capturedAt {
                        Text("Offline preview · Captured \(capturedAt.formatted(.relative(presentation: .named)))")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(DesignTokens.Colors.primaryText)
                    } else {
                        Text("Offline preview")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(DesignTokens.Colors.primaryText)
                    }
                }
                .padding(.horizontal, DesignTokens.Spacing.control)
                .padding(.vertical, DesignTokens.Spacing.compact)
                .background(.regularMaterial, in: Capsule())
                .overlay {
                    Capsule()
                        .stroke(DesignTokens.Colors.border.opacity(0.6), lineWidth: 0.5)
                }
                .padding(DesignTokens.Spacing.control)
                .allowsHitTesting(false)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Offline snapshot preview")
        } else {
            ContentUnavailableView {
                Label("You're offline", systemImage: "wifi.slash")
            } description: {
                Text(destinationChrome.offlineMessage)
            } actions: {
                HStack(spacing: DesignTokens.Spacing.control) {
                    if hasScratchpad {
                        Button("Open Scratchpad") {
                            scratchpadController.open()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    Button("Retry") {
                        repinCurrentPage()
                    }
                    .buttonStyle(.bordered)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(DesignTokens.Colors.background)
        }
    }

    private var reloadGlyph: ReloadGlyph {
        ReloadIconSwapPolicy.glyph(
            sessionState: webSession.state,
            successHoldExpiresAt: reloadSuccessHoldExpiresAt,
            now: Date()
        )
    }

    private var reloadControlAccessibilityLabel: String {
        switch reloadGlyph {
        case .idle:
            destinationChrome.reloadAccessibilityLabel
        case .loading:
            destinationChrome == .customPinned ? "Loading page" : "Loading Notion page"
        case .success:
            "Reload complete"
        }
    }

    @ViewBuilder
    private func statusBanner(_ banner: PiPStatusBannerKind) -> some View {
        switch banner {
        case let .browserLogin(browserLogin):
            HStack(spacing: DesignTokens.Spacing.control) {
                Label(browserLogin.message, systemImage: "person.badge.key")
                    .font(.caption)
                Spacer()
                if browserLogin.showsProgress {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("Waiting for browser sign-in")
                }
                Button(browserLogin.actionTitle, action: continueLoginInBrowser)
                    .disabled(!browserLogin.actionIsEnabled)
                    .accessibilityLabel(browserLogin.actionTitle)
            }
            .padding(.horizontal, DesignTokens.Spacing.control)
            .padding(.vertical, DesignTokens.Spacing.compact)
            .accessibilityElement(children: .contain)

            Divider()
        case .offlineReloadGuard:
            HStack(spacing: DesignTokens.Spacing.control) {
                Label(
                    "You're offline. Reloading will clear this live page.",
                    systemImage: "exclamationmark.triangle"
                )
                .font(.caption)
                Spacer()
                Button("Keep Page") {
                    webSession.dismissOfflineReloadConfirmation()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Button("Reload Anyway") {
                    webSession.confirmOfflineReload()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
            .padding(.horizontal, DesignTokens.Spacing.control)
            .padding(.vertical, DesignTokens.Spacing.compact)
            .accessibilityElement(children: .contain)

            Divider()
        case .offline:
            HStack(spacing: DesignTokens.Spacing.control) {
                Label(
                    destinationChrome.offlineMessage,
                    systemImage: "wifi.slash"
                )
                .font(.caption)
                Spacer()
                if hasScratchpad {
                    Button("Scratchpad") {
                        scratchpadController.open()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                Button("Retry", action: repinCurrentPage)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityLabel("Retry loading page")
            }
            .padding(.horizontal, DesignTokens.Spacing.control)
            .padding(.vertical, DesignTokens.Spacing.compact)
            .accessibilityElement(children: .contain)

            Divider()
        case .offlineLive:
            HStack(spacing: DesignTokens.Spacing.control) {
                Label(
                    "Offline · Keeping page open",
                    systemImage: "wifi.slash"
                )
                .font(.caption)
                .foregroundStyle(DesignTokens.Colors.secondaryText)
                Spacer()
                if hasScratchpad {
                    Button("Scratchpad") {
                        scratchpadController.open()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .padding(.horizontal, DesignTokens.Spacing.control)
            .padding(.vertical, DesignTokens.Spacing.compact)
            .accessibilityElement(children: .contain)

            Divider()
        case let .scratchpadReady(count):
            HStack(spacing: DesignTokens.Spacing.control) {
                Label(
                    count == 1
                        ? "1 scratchpad note ready"
                        : "\(count) scratchpad notes ready",
                    systemImage: "square.and.pencil"
                )
                .font(.caption)
                .foregroundStyle(DesignTokens.Colors.primaryText)
                Spacer()
                Button("Review & Send") {
                    scratchpadController.open()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
            .padding(.horizontal, DesignTokens.Spacing.control)
            .padding(.vertical, DesignTokens.Spacing.compact)
            .accessibilityElement(children: .contain)

            Divider()
        case .failedLoad:
            let presentation = destinationChrome.failedLoadPresentation
            HStack(spacing: DesignTokens.Spacing.control) {
                Label(presentation.message, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(DesignTokens.Colors.error)
                    .accessibilityLabel(presentation.message)
                Spacer()
                Button("Try Again", action: repinCurrentPage)
                    .accessibilityLabel(presentation.retryAccessibilityLabel)
            }
            .padding(.horizontal, DesignTokens.Spacing.control)
            .padding(.vertical, DesignTokens.Spacing.compact)
            .accessibilityElement(children: presentation.childBehavior.swiftUIValue)

            Divider()
        }
    }
}

enum PiPStatusBannerKind: Equatable {
    case browserLogin(NotionBrowserLoginPresentation)
    case offlineReloadGuard
    case offline
    case offlineLive
    case scratchpadReady(count: Int)
    case failedLoad

    init?(
        sessionState: NotionWebSessionState,
        browserLogin: NotionBrowserLoginPresentation?,
        isNetworkOffline: Bool = false,
        offlineReloadConfirmationPending: Bool = false,
        readyScratchpadNoteCount: Int = 0
    ) {
        if let browserLogin {
            self = .browserLogin(browserLogin)
        } else if offlineReloadConfirmationPending {
            self = .offlineReloadGuard
        } else if sessionState == .offline {
            self = .offline
        } else if case .failed = sessionState {
            self = .failedLoad
        } else if isNetworkOffline, sessionState == .active {
            self = .offlineLive
        } else if readyScratchpadNoteCount > 0 {
            self = .scratchpadReady(count: readyScratchpadNoteCount)
        } else {
            return nil
        }
    }
}

private struct PiPGhostModeToolbarButton: View {
    @ObservedObject var controller: PanelOverlayAppearanceController

    var body: some View {
        Button {
            controller.toggleGhostMode()
        } label: {
            Image(systemName: "rectangle.dashed")
                .frame(
                    width: PanelCornerControls.minimumHitTarget,
                    height: PanelCornerControls.minimumHitTarget
                )
                .contentShape(Rectangle())
        }
        .chromePressStyle()
        .foregroundStyle(
            controller.isGhostModeEnabled
                ? DesignTokens.Colors.action
                : DesignTokens.Colors.primaryText
        )
        .accessibilityLabel(
            controller.isGhostModeEnabled
                ? "Exit Ghost Mode"
                : "Enable Ghost Mode (click-through)"
        )
        .help(
            controller.isGhostModeEnabled
                ? "Exit Ghost Mode (⌥⌘G)"
                : "Ghost Mode: let clicks pass through Perch (⌥⌘G)"
        )
    }
}

private struct PiPGhostIndicatorView: View {
    @ObservedObject var controller: PanelOverlayAppearanceController

    var body: some View {
        if controller.presentation.showsGhostIndicator {
            HStack(spacing: DesignTokens.Spacing.compact) {
                Image(systemName: "rectangle.dashed")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(DesignTokens.Colors.action)
                if controller.presentation.isTemporarilyEngagedFromGhost {
                    Text("Ghost paused")
                        .font(.caption2.weight(.medium))
                    Button("Exit") {
                        controller.exitGhostModeAndInteract()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                    .accessibilityLabel("Exit Ghost Mode")
                } else {
                    Text("Ghost · Hold ⌥")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(DesignTokens.Colors.secondaryText)
                }
            }
            .padding(.horizontal, DesignTokens.Spacing.control)
            .padding(.vertical, DesignTokens.Spacing.compact)
            .background(
                .regularMaterial,
                in: Capsule()
            )
            .overlay {
                Capsule()
                    .stroke(DesignTokens.Colors.border.opacity(0.6), lineWidth: 0.5)
            }
            .allowsHitTesting(controller.presentation.isTemporarilyEngagedFromGhost)
            .accessibilityElement(children: .contain)
        }
    }
}

private struct PiPZoomBadgeView: View {
    let zoom: Double

    var body: some View {
        Text(PageZoomPolicy.percentageLabel(for: zoom))
            .font(.caption.monospacedDigit().weight(.medium))
            .foregroundStyle(DesignTokens.Colors.primaryText)
            .padding(.horizontal, DesignTokens.Spacing.control)
            .padding(.vertical, DesignTokens.Spacing.compact)
            .background(
                .regularMaterial,
                in: Capsule()
            )
            .overlay {
                Capsule()
                    .stroke(DesignTokens.Colors.border.opacity(0.6), lineWidth: 0.5)
            }
            .allowsHitTesting(false)
            .accessibilityLabel("Page zoom \(PageZoomPolicy.percentageLabel(for: zoom))")
    }
}

private struct NotionToolbarMark: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovering = false

    var body: some View {
        let transform = ToolbarIconMotionPolicy.transform(
            for: .external,
            isHovering: isHovering,
            reducesMotion: reduceMotion
        )

        ZStack {
            RoundedRectangle(cornerRadius: 1.5)
                .stroke(lineWidth: 1.2)
            Text("N")
                .font(.system(size: 11, weight: .black, design: .serif))
                .offset(y: -0.25)
        }
        .frame(width: 15, height: 15)
        .offset(transform.offset)
        .scaleEffect(transform.scale)
        .frame(
            width: PanelCornerControls.minimumHitTarget,
            height: PanelCornerControls.minimumHitTarget
        )
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .animation(
            ToolbarHoverMotion.animation(
                isHovering: isHovering,
                reducesMotion: reduceMotion
            ),
            value: isHovering
        )
        .accessibilityHidden(true)
    }
}
