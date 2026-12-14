import Foundation

extension AppRuntime {
    @discardableResult
    func applyGlobalShortcut(_ shortcut: GlobalShortcut) -> Bool {
        guard shortcut.isValid else { return false }
        do {
            try shortcutRegistrar.register(shortcut: shortcut) { [weak self] event in
                self?.handleGlobalShortcut(event)
            }
            cancelShortcutGesture(restashTransientPanel: true)
            publishGlobalShortcut(shortcut)
            shortcutStore.save(shortcut)
            shortcutRegistrationDidChange()
            resolveServiceIssue(.globalShortcutUnavailable)
            return true
        } catch {
            logger.error("Global shortcut registration failed")
            reportServiceIssue(.globalShortcutUnavailable)
            return false
        }
    }

    func resetGlobalShortcut() {
        _ = applyGlobalShortcut(.default)
    }

    func setHoldToPeekEnabled(_ enabled: Bool) {
        guard enabled != holdToPeekEnabled else { return }
        cancelShortcutGesture(restashTransientPanel: true)
        holdToPeekPreferenceStore.save(enabled)
        publishHoldToPeekEnabled(enabled)
    }

    func setStashHandleHidden(_ hidden: Bool) {
        guard hidden != stashHandleHidden else { return }
        stashHandleVisibilityPreferenceStore.save(hidden)
        pinCoordinator.setStashHandleHidden(hidden)
        publishStashHandleHidden(hidden)
    }

    func recoverShortcut(trigger: ShortcutRecoveryTrigger) {
        let expectedGeneration = shortcutRegistrationGeneration
        let panelFailure = revalidationFailure(from: shortcutRegistrar)
        guard expectedGeneration == shortcutRegistrationGeneration else { return }

        updateShortcutHealth(
            issue: .globalShortcutUnavailable,
            failure: panelFailure
        )
        if panelFailure != nil {
            cancelShortcutGesture(restashTransientPanel: true)
        }
        if trigger == .lifecycleEvent,
           panelFailure == .transient
        {
            shortcutLifecycleCoordinator?.requestRetry()
        }
    }

    func setMenuBarIconVisibility(_ isVisible: Bool) {
        menuBarIconPreferenceStore.save(isVisible)
        publishMenuBarIconVisibility(isVisible)
    }

    func performStatusMenuContextCommand(_ command: StatusMenuContextCommand) {
        cancelShortcutGesture(restashTransientPanel: false)
        switch command {
        case .openSettings:
            if activePage == nil {
                presentCurrentPageSetup()
            } else {
                settingsWindowPresenter?.show()
            }
        case .stash:
            guard pipPresentationState == .visible else { return }
            _ = performExplicitStashWithFocusRestoration {
                pinCoordinator.stashOrRestoreCurrentPage()
            }
        case .show:
            guard pipPresentationState == .stashed else { return }
            peekFocusRestorer.captureReturnTarget()
            if !pinCoordinator.stashOrRestoreCurrentPage() {
                peekFocusRestorer.clearReturnTarget()
            }
        }
    }

    func handleMenuBarActivation() {
        cancelShortcutGesture(restashTransientPanel: false)
        switch pinCoordinator.presentationState {
        case .stashed:
            peekFocusRestorer.captureReturnTarget()
            guard pinCoordinator.stashOrRestoreCurrentPage() else {
                peekFocusRestorer.clearReturnTarget()
                presentCurrentPageSetup()
                return
            }
        case .visible:
            guard performExplicitStashWithFocusRestoration({
                pinCoordinator.stashOrRestoreCurrentPage()
            }) else {
                presentCurrentPageSetup()
                return
            }
        case .unavailable:
            guard pinCoordinator.stashOrRestoreCurrentPage() else {
                presentCurrentPageSetup()
                return
            }
        }
    }

    @discardableResult
    func validatePageURL() -> Bool {
        switch pinCoordinator.page(from: pageURLText) {
        case let .success(page):
            activate(page: page, source: .typedURL)
            pageURLInputState.showOpened(page: page)
            return true
        case .failure:
            showValidationFailure("Use a Notion page URL (https:// or notion://) with a page ID.")
            return false
        }
    }

    func pin(page: NotionPageReference) {
        activate(page: page, source: .pagePicker)
    }

    func reloadSavedPin() {
        if let activeCustomURL {
            pinCoordinator.reloadCustomPinnedURL(activeCustomURL)
            return
        }
        guard let activePage else { return }
        pinCoordinator.reloadPinnedPage(activePage)
    }

    func activate(page: NotionPageReference, source: PageActivationSource) {
        if source == .notionWebSession, refreshActivePageInPlace(page) {
            return
        }
        activate(page: page, source: source, restoration: nil)
    }

    /// Updates the open page's title and URL without activating it again.
    ///
    /// Notion renames the open page, both its document title and its URL slug, on
    /// every keystroke in the page title. Running the full activation for each one
    /// re-activated the app, re-fronted the panel and wrote to the store per
    /// keystroke, which made typing in the title stutter. A rename is still the
    /// same page, so it only refreshes the published page and saves the new title
    /// once the renaming stops.
    private func refreshActivePageInPlace(_ page: NotionPageReference) -> Bool {
        guard activeCustomURL == nil,
              let currentPage = activePage,
              currentPage.pageID == page.pageID,
              pinCoordinator.currentPage?.pageID == page.pageID
        else {
            return false
        }
        if currentPage == page {
            return true
        }
        publishRename(of: page)
        schedulePersistenceAfterRename(of: page)
        return true
    }

    private func schedulePersistenceAfterRename(of page: NotionPageReference) {
        renamePersistenceTask?.cancel()
        let delay = renamePersistenceDelay
        renamePersistenceTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, activePage == page else { return }
            renamePersistenceTask = nil
            enqueuePersistence(of: page)
        }
    }

    func activate(
        page: NotionPageReference,
        source: PageActivationSource,
        restoration: DurablePageRestoration?
    ) {
        activate(page: page, source: source, persist: true, restoration: restoration)
    }

    func activateRecentPage(_ selection: PiPRecentPageSelection) {
        guard case let .activate(page, restoration) = selection else { return }
        activate(
            page: page,
            source: .pageSwitcher,
            restoration: restoration
        )
    }

    func handleOpenURLs(_ urls: [URL]) {
        for (page, source) in pinCoordinator.externalPages(from: urls) {
            activate(page: page, source: .externalRoute(source))
        }
    }

    func registerGlobalShortcut() {
        _ = applyGlobalShortcut(globalShortcut)
    }

    func restorePinnedPage(
        _ page: NotionPageReference,
        restoration: DurablePageRestoration?,
        expectedGeneration: Int,
        stashed: Bool = false
    ) {
        guard expectedGeneration == pageSelectionGeneration, !Task.isCancelled else { return }
        activate(
            page: page,
            source: .restored,
            persist: false,
            restoration: restoration,
            stashed: stashed
        )
    }

    private func activate(
        page: NotionPageReference,
        source: PageActivationSource,
        persist: Bool,
        restoration: DurablePageRestoration? = nil,
        stashed: Bool = false
    ) {
        cancelShortcutGesture(restashTransientPanel: false)
        pageSelectionGeneration &+= 1
        renamePersistenceTask?.cancel()
        renamePersistenceTask = nil
        if persist {
            restorePinnedPageTask?.cancel()
            restorePinnedPageTask = nil
        }
        if stashed {
            pinCoordinator.restoreStashed(page: page, restoration: restoration)
        } else {
            pinCoordinator.pin(page: page, restoration: restoration)
        }
        publishActivation(page: page, source: source)

        if persist {
            enqueuePersistence(of: page)
        }
    }

    func beginStatusItemPeek() -> Bool {
        cancelShortcutGesture(restashTransientPanel: false)
        guard pinCoordinator.presentationState == .stashed else { return false }
        statusItemPeekGeneration &+= 1
        let generation = statusItemPeekGeneration
        peekFocusRestorer.beginPeek()
        peekFocusRestorer.captureReturnTarget()
        guard pinCoordinator.showCurrentPage() else {
            peekFocusRestorer.cancelPeek()
            peekFocusRestorer.clearReturnTarget()
            return false
        }
        statusItemPeekState = .peeking(generation: generation)
        return true
    }

    func commitStatusItemPeek() {
        guard case .peeking = statusItemPeekState else { return }
        statusItemPeekState = .idle
        peekFocusRestorer.cancelPeek()
        accessibilityAnnouncementPoster.announce("Perch will stay open")
    }

    func cancelStatusItemPeek(restashTransientPanel: Bool = true) {
        guard case .peeking = statusItemPeekState else { return }
        statusItemPeekState = .idle
        statusItemPeekGeneration &+= 1
        guard restashTransientPanel,
              pinCoordinator.presentationState == .visible,
              pinCoordinator.stashCurrentPageImmediately()
        else {
            peekFocusRestorer.cancelPeek()
            if restashTransientPanel {
                peekFocusRestorer.clearReturnTarget()
            }
            return
        }
        peekFocusRestorer.finishPeek()
        peekFocusRestorer.clearReturnTarget()
    }

    private func handleGlobalShortcut(_ event: GlobalShortcutEvent) {
        switch event {
        case .pressed:
            acknowledgeSummon()
            cancelStatusItemPeek(restashTransientPanel: false)
            guard holdToPeekEnabled else {
                handleImmediateShortcutPress()
                return
            }
            handlePeekShortcutPress()
        case .released:
            handleShortcutRelease()
        }
    }

    private func handlePeekShortcutPress() {
        switch shortcutGestureState {
        case let .awaitingSecondPress(generation):
            shortcutGestureTimer?.cancel()
            shortcutGestureTimer = nil
            shortcutGestureState = .persistent(generation: generation)
            peekFocusRestorer.cancelPeek()
            accessibilityAnnouncementPoster.announce("Perch will stay open")
        case .idle:
            switch pinCoordinator.presentationState {
            case .unavailable:
                handleImmediateShortcutPress()
            case .visible:
                beginSuppressingRelease()
                _ = performExplicitStashWithFocusRestoration {
                    pinCoordinator.stashOrRestoreCurrentPage()
                }
            case .stashed:
                beginTransientPeek()
            }
        case .peeking, .persistent, .suppressingRelease:
            break
        }
    }

    private func beginTransientPeek() {
        shortcutGestureGeneration &+= 1
        let generation = shortcutGestureGeneration
        let measurement = ShortcutPresentationMeasurement(
            signposter: performanceSignposter,
            requestToken: performanceSignposter.begin(.shortcutPressToPresentationRequest),
            usefulContentToken: performanceSignposter.begin(.shortcutPressToUsefulContent)
        )
        peekFocusRestorer.beginPeek()
        peekFocusRestorer.captureReturnTarget()
        guard pinCoordinator.showCurrentPageFromShortcut(measurement: measurement) else {
            peekFocusRestorer.cancelPeek()
            peekFocusRestorer.clearReturnTarget()
            shortcutGestureState = .idle
            return
        }
        shortcutGestureState = .peeking(
            generation: generation,
            deadlineElapsed: false
        )
        shortcutGestureTimer = shortcutGestureScheduler.schedule(
            after: shortcutHoldDuration
        ) { [weak self] in
            self?.shortcutGestureDeadlineReached(generation: generation)
        }
    }

    private func handleShortcutRelease() {
        switch shortcutGestureState {
        case let .peeking(generation, deadlineElapsed):
            if deadlineElapsed {
                finishTransientPeek(generation: generation)
            } else {
                shortcutGestureState = .awaitingSecondPress(generation: generation)
            }
        case .persistent, .suppressingRelease:
            shortcutGestureState = .idle
        case .idle, .awaitingSecondPress:
            break
        }
    }

    private func shortcutGestureDeadlineReached(generation: UInt) {
        switch shortcutGestureState {
        case let .peeking(activeGeneration, _) where activeGeneration == generation:
            shortcutGestureTimer = nil
            shortcutGestureState = .peeking(
                generation: generation,
                deadlineElapsed: true
            )
        case let .awaitingSecondPress(activeGeneration) where activeGeneration == generation:
            shortcutGestureTimer = nil
            finishTransientPeek(generation: generation)
        default:
            break
        }
    }

    private func finishTransientPeek(generation: UInt) {
        guard shortcutGestureState.generation == generation else { return }
        shortcutGestureTimer?.cancel()
        shortcutGestureTimer = nil
        shortcutGestureState = .idle
        if pinCoordinator.presentationState == .visible,
           pinCoordinator.stashCurrentPageImmediately()
        {
            peekFocusRestorer.finishPeek()
        } else {
            peekFocusRestorer.cancelPeek()
        }
        peekFocusRestorer.clearReturnTarget()
    }

    func cancelShortcutGesture(restashTransientPanel: Bool) {
        let wasTransient = shortcutGestureState.isTransient
        shortcutGestureGeneration &+= 1
        shortcutGestureTimer?.cancel()
        shortcutGestureTimer = nil
        shortcutGestureState = .idle
        if statusItemPeekState != .idle {
            cancelStatusItemPeek(restashTransientPanel: restashTransientPanel)
        }
        guard wasTransient else { return }
        guard restashTransientPanel,
              pinCoordinator.presentationState == .visible,
              pinCoordinator.stashCurrentPageImmediately()
        else {
            peekFocusRestorer.cancelPeek()
            if restashTransientPanel {
                peekFocusRestorer.clearReturnTarget()
            }
            return
        }
        peekFocusRestorer.finishPeek()
        peekFocusRestorer.clearReturnTarget()
    }

    private func beginSuppressingRelease() {
        shortcutGestureGeneration &+= 1
        shortcutGestureState = .suppressingRelease(
            generation: shortcutGestureGeneration
        )
    }

    private func handleImmediateShortcutPress() {
        guard shortcutGestureState == .idle else { return }
        beginSuppressingRelease()
        handleGlobalShortcutTap()
    }

    private func handleGlobalShortcutTap() {
        switch pinCoordinator.presentationState {
        case .stashed:
            peekFocusRestorer.captureReturnTarget()
            guard pinCoordinator.performGlobalShortcutAction() else {
                peekFocusRestorer.clearReturnTarget()
                presentCurrentPageSetup()
                return
            }
        case .visible where !pinCoordinator.isExpanded:
            guard performExplicitStashWithFocusRestoration({
                pinCoordinator.performGlobalShortcutAction()
            }) else {
                presentCurrentPageSetup()
                return
            }
        case .visible, .unavailable:
            guard pinCoordinator.performGlobalShortcutAction() else {
                presentCurrentPageSetup()
                return
            }
        }
    }

    @discardableResult
    private func performExplicitStashWithFocusRestoration(
        _ action: () -> Bool
    ) -> Bool {
        isRestoringReturnTargetOnStash = true
        defer { isRestoringReturnTargetOnStash = false }
        let didStash = action()
        if didStash {
            peekFocusRestorer.restoreReturnTarget()
        }
        return didStash
    }

    private func showValidationFailure(_ message: String) {
        pageURLInputState.showValidationFailure(message)
    }

    private func shortcutRegistrationDidChange() {
        cancelShortcutGesture(restashTransientPanel: true)
        shortcutRegistrationGeneration &+= 1
        shortcutLifecycleCoordinator?.invalidatePendingRecovery()
    }

    private func revalidationFailure(
        from registrar: any GlobalShortcutRegistering
    ) -> GlobalShortcutRegistrationFailure? {
        do {
            try registrar.revalidate()
            return nil
        } catch let failure as GlobalShortcutRegistrationFailure {
            return failure
        } catch {
            return .transient
        }
    }

    private func updateShortcutHealth(
        issue: ServiceHealthIssue,
        failure: GlobalShortcutRegistrationFailure?
    ) {
        if failure == nil {
            resolveServiceIssue(issue)
        } else {
            reportServiceIssue(issue)
        }
    }
}

private extension ShortcutPeekGestureState {
    var generation: UInt? {
        switch self {
        case .idle:
            nil
        case let .peeking(generation, _),
             let .awaitingSecondPress(generation),
             let .persistent(generation),
             let .suppressingRelease(generation):
            generation
        }
    }

    var isTransient: Bool {
        switch self {
        case .peeking, .awaitingSecondPress:
            true
        case .idle, .persistent, .suppressingRelease:
            false
        }
    }
}
