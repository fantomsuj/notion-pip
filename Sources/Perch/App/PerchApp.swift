import AppKit
import Combine
import OSLog

@main
enum PerchApp {
    static func main() {
        do {
            try ApplicationLaunch.run(
                claimInstance: {
                    try ApplicationInstanceCoordinator().claim()
                },
                prepareApplication: {
                    let coldLaunchToken = AppPerformanceSignposter.shared.begin(
                        .coldLaunchToReady
                    )
                    return (AppComposition(), coldLaunchToken)
                },
                runApplication: { preparedApplication, _ in
                    let (composition, coldLaunchToken) = preparedApplication
                    let appDelegate = AppDelegate()
                    let application = NSApplication.shared
                    application.delegate = appDelegate
                    application.mainMenu = AppMainMenuFactory.make()
                    #if PERCH_DEVELOPER
                    composition.developerTools.install(in: application.mainMenu)
                    #endif
                    AppStartup.start(
                        runtime: composition.runtime,
                        appDelegate: appDelegate,
                        coldLaunchToken: coldLaunchToken,
                        applicationDidFinishLaunching: {
                            composition.applicationDidFinishLaunching()
                        },
                        prepareAdditionalTermination: {
                            await composition.prepareForTermination()
                        }
                    )
                    application.run()
                }
            )
        } catch {
            Logger(subsystem: "com.fantomsuj.Perch", category: "lifecycle")
                .fault("Unable to claim the application instance lock")
        }
    }
}

@MainActor
enum AppStartup {
    static func start(
        runtime: AppRuntime,
        appDelegate: AppDelegate,
        coldLaunchToken: PerformanceIntervalToken? = nil,
        performanceSignposter: any PerformanceSignposting = AppPerformanceSignposter.shared,
        applicationDidFinishLaunching: @escaping @MainActor () -> Void = {},
        prepareAdditionalTermination: (@MainActor () async -> Void)? = nil
    ) {
        runtime.start()
        appDelegate.bind(
            coldLaunchToken: coldLaunchToken,
            performanceSignposter: performanceSignposter
        )
        appDelegate.bind(applicationDidFinishLaunching: applicationDidFinishLaunching)
        appDelegate.bind {
            await prepareAdditionalTermination?()
            await runtime.prepareForTermination()
            return true
        }
        appDelegate.bind(urlHandler: runtime)
    }
}

@MainActor
private final class AppComposition {
    let runtime: AppRuntime
    let onboardingCoordinator: OnboardingCoordinator
    let startupRecoveryCoordinator: StartupRecoveryCoordinator

    private let settingsWindowPresenter: SettingsWindowPresenter
    private let recoveryGuardedSettingsWindowPresenter:
        RecoveryGuardedSettingsWindowPresenter
    private let storageRecoveryController: StorageRecoveryController?
    private let storageRecoveryPresenter: (any AppWindowPresenting)?
    private let statusItemController: StatusItemController
    private let updaterController: AppUpdaterController
    private let panelSizeController: PanelSizeController
    private let panelPositionController: PanelPositionController
    private let overlayAppearanceController: PanelOverlayAppearanceController
    private let connectivityMonitor: NetworkConnectivityMonitor
    private let webSession: NotionWebSession
    private let scratchpadController: OfflineScratchpadController
    private let webKitCacheMaintenance: WebKitCacheMaintenance
    private let allowsBackgroundLaunchPrewarm: @MainActor () -> Bool
    private let agentStreamingService: AgentStreamingService
    private let agentStreamNotificationDelegate: AgentStreamNotificationDelegate
    private let saveActivePageRestoration: @MainActor () async -> Void
    private var statusItemAppearanceCancellable: AnyCancellable?
    private var didFinishLaunching = false
    private var pendingStashedLaunchPrewarm = false
    private var launchPrewarmTask: Task<Void, Never>?
    private var cacheMaintenanceTask: Task<Void, Never>?
    #if PERCH_DEVELOPER
    let developerTools: DeveloperToolsController
    #endif

    func applicationDidFinishLaunching() {
        didFinishLaunching = true
        connectivityMonitor.start()
        NotionContentBlockerController.shared.precompile()
        updaterController.start()
        agentStreamingService.startIfPreferred()
        startupRecoveryCoordinator.applicationDidFinishLaunching()
        scheduleStashedLaunchPrewarmIfReady()
        scheduleWebKitCacheMaintenance()
        #if PERCH_DEVELOPER
        developerTools.showHUDIfRequestedAtLaunch()
        #endif
    }

    private func scheduleWebKitCacheMaintenance() {
        cacheMaintenanceTask?.cancel()
        cacheMaintenanceTask = Task(priority: .utility) { @MainActor [weak self] in
            // Keep ColdLaunchToReady clear before checking disk cache growth.
            await Task.yield()
            guard !Task.isCancelled, let self else { return }
            _ = await self.webKitCacheMaintenance.runIfNeeded()
        }
    }

    private func markStashedLaunchRestored() {
        pendingStashedLaunchPrewarm = true
        scheduleStashedLaunchPrewarmIfReady()
    }

    private func scheduleStashedLaunchPrewarmIfReady() {
        guard didFinishLaunching,
              pendingStashedLaunchPrewarm,
              allowsBackgroundLaunchPrewarm()
        else {
            return
        }
        pendingStashedLaunchPrewarm = false
        launchPrewarmTask?.cancel()
        launchPrewarmTask = Task(priority: .utility) { @MainActor [weak self] in
            // Let ColdLaunchToReady and initial launch presentation finish
            // before warming the stashed WebView in the background.
            await Task.yield()
            guard !Task.isCancelled, let self else { return }
            self.webSession.prewarmIfEvicted()
        }
    }

    func prepareForTermination() async {
        pendingStashedLaunchPrewarm = false
        launchPrewarmTask?.cancel()
        launchPrewarmTask = nil
        cacheMaintenanceTask?.cancel()
        cacheMaintenanceTask = nil
        scratchpadController.flushPendingSave()
        connectivityMonitor.stop()
        await saveActivePageRestoration()
        await webSession.captureActivePageSnapshotForTermination()
        await agentStreamingService.prepareForTermination()
    }

    init() {
        let actionRelay = AppCommandActionRelay()
        let onboardingPreferenceStore = OnboardingPreferenceStore()
        let overlayAppearanceController = PanelOverlayAppearanceController()
        let connectivityMonitor = NetworkConnectivityMonitor()
        let webKitCacheMaintenance = WebKitCacheMaintenance(
            isOnline: { !connectivityMonitor.status.isOffline }
        )
        let webSession = NotionWebSession(
            compactPiPModeEnabled: overlayAppearanceController.preferences.compactPiPModeEnabled,
            connectivityMonitor: connectivityMonitor
        )
        let scratchpadController = OfflineScratchpadController(
            target: webSession
        )
        webSession.onOfflineNewPageRequested = { [weak scratchpadController] in
            scratchpadController?.open(creatingNewNote: true)
        }
        overlayAppearanceController.onCompactPiPModeChange = { [weak webSession] enabled in
            webSession?.setCompactPiPModeEnabled(enabled)
        }
        #if PERCH_DEVELOPER
        developerTools = DeveloperToolsController(webSession: webSession)
        #endif
        let agentStreamController = AgentStreamController(
            target: webSession,
            notifier: AgentStreamUserNotifier()
        )
        let agentStreamingService = AgentStreamingService(
            controller: agentStreamController
        )
        let agentStreamNotificationDelegate = AgentStreamNotificationDelegate(
            controller: agentStreamController
        )
        AgentStreamUserNotifier.installNotificationCenterDelegate(
            agentStreamNotificationDelegate
        )

        do {
            try LegacyPersonalTokenCleanup().runIfNeeded()
        } catch let LegacyPersonalTokenRemovalError.unexpectedStatus(status) {
            Logger(subsystem: "com.fantomsuj.Perch", category: "cleanup")
                .error("Legacy personal-token cleanup failed status=\(status, privacy: .public)")
        } catch {
            Logger(subsystem: "com.fantomsuj.Perch", category: "cleanup")
                .error("Legacy personal-token cleanup failed")
        }

        let persistenceResult = PersistenceBootstrapper.live().bootstrap()
        let pageRepository = persistenceResult.pageRepository
        let recoveryContext = persistenceResult.recoveryContext
        if recoveryContext != nil {
            Logger(subsystem: "com.fantomsuj.Perch", category: "persistence")
                .error("Persistent store unavailable")
        }
        let startupPresentationGate = StartupPresentationGate(
            recoveryRequired: recoveryContext != nil
        )

        let panelSizeController = PanelSizeController()
        let panelPositionController = PanelPositionController()
        let updaterController = AppUpdaterController()
        let commandModel = AppCommandModel(
            newNotionPage: { actionRelay.openNewNotionPage() },
            openScratchpad: { actionRelay.openScratchpad() },
            settings: { actionRelay.showSettings() },
            gettingStarted: { actionRelay.showGettingStarted() },
            hasPendingUpdate: { updaterController.reminder.isPending },
            canCheckForUpdates: { [weak updaterController] in
                updaterController?.canCheckForUpdates ?? false
            },
            checkForUpdates: { [weak updaterController] in
                updaterController?.checkForUpdates()
            },
            quit: { actionRelay.quit() }
        )
        let recentPageSelectionRelay = PiPRecentPageSelectionRelay()
        let recentPagesController = PiPRecentPagesShelfController(
            store: pageRepository,
            currentPageProvider: recentPageSelectionRelay.currentPage
        )
        let notionPageDropComposition = NotionPageDropComposition(
            recentPagesController: recentPagesController,
            onSelectRecentPage: recentPageSelectionRelay.perform,
            dropTitleProvider: pageRepository
        )
        let stashHandle = notionPageDropComposition.stashHandle
        let switchToPageIDRelay = SwitchToPageIDRelay()
        let panelCoordinator = PiPPanelCoordinator(
            webSession: webSession,
            commandModel: commandModel,
            onReloadSavedPin: { actionRelay.reloadSavedPin() },
            onReturnToNotion: { actionRelay.returnToNotionPage() },
            panelSizeController: panelSizeController,
            panelPositionController: panelPositionController,
            overlayAppearanceController: overlayAppearanceController,
            agentStreamController: agentStreamController,
            scratchpadController: scratchpadController,
            onSwitchToPageID: switchToPageIDRelay.perform,
            stashHandle: stashHandle
        )
        let allowsBackgroundLaunchPrewarm: @MainActor () -> Bool = {
            startupPresentationGate.allowsCompetingPresentation
                && !onboardingPreferenceStore.shouldPresent(
                    version: OnboardingCoordinator.currentVersion
                )
        }
        let runtime = AppRuntime(
            panelCoordinator: panelCoordinator,
            pageRepository: pageRepository,
            initialServiceHealth: persistenceResult.initialServiceHealth,
            automaticSettingsPresentationAllowed: allowsBackgroundLaunchPrewarm
        )

        actionRelay.reloadSavedPinAction = { [weak runtime] in
            runtime?.reloadSavedPin()
        }
        actionRelay.returnToNotionPageAction = { [weak runtime] in
            runtime?.returnToNotionPage()
        }
        actionRelay.newNotionPageAction = { [weak runtime] in
            runtime?.createNewNotionPage()
        }
        actionRelay.openScratchpadAction = { [weak runtime, weak scratchpadController] in
            guard let scratchpadController else { return }
            _ = runtime?.pinCoordinator.showCurrentPage()
            scratchpadController.open()
        }
        switchToPageIDRelay.handler = { [weak runtime] pageID in
            guard let runtime, let pageRepository else { return }
            Task { @MainActor [weak runtime] in
                guard let runtime,
                      let workingSet = try? await pageRepository.workingSet()
                else {
                    return
                }
                let canonical = PageWorkingSetPolicy.standard.canonicalID(pageID)
                let match = (workingSet.pinnedPages + workingSet.recentPages)
                    .first { PageWorkingSetPolicy.standard.canonicalID($0.pageID) == canonical }
                if let match,
                   let basePage = try? NotionPageReference(validating: match.canonicalURL)
                {
                    let page = basePage.resolvingDisplayTitle(match.displayTitle)
                    let restoration = workingSet.restoration(for: canonical)
                    runtime.activate(
                        page: page,
                        source: .pageSwitcher,
                        restoration: restoration
                    )
                }
            }
        }
        webSession.onPageResolved = { [weak runtime, weak webSession] page in
            // A rename of the open page (Notion does one per keystroke in the
            // title) leaves the working set as it was.
            let changesPage = runtime?.activePage?.pageID != page.pageID
            runtime?.activate(page: page, source: .notionWebSession)
            guard changesPage else { return }
            Self.retainWorkingSetSnapshots(
                in: webSession,
                from: pageRepository
            )
        }
        webSession.onRestorationCaptured = { restoration in
            guard let pageRepository else { return }
            Task {
                _ = try? await pageRepository.saveRestoration(restoration)
            }
        }
        recentPageSelectionRelay.handler = { [weak runtime] selection in
            runtime?.activateRecentPage(selection)
        }
        recentPageSelectionRelay.currentPageProvider = { [weak runtime] in
            runtime?.activePage
        }
        notionPageDropComposition.bind(to: runtime)

        let settingsWindowPresenter = SettingsWindowPresenter { closeHandler in
            // Reading the login item's status is a blocking call to a system
            // service, so it waits until Settings is opened instead of running
            // on every launch.
            AppWindowFactory.makeSettings(
                runtime: runtime,
                panelSizeController: panelSizeController,
                launchAtLoginService: LaunchAtLoginService(),
                agentStreamingService: agentStreamingService,
                overlayAppearanceController: overlayAppearanceController,
                webSession: webSession,
                closeRequestHandler: closeHandler
            )
        }
        let recoveryGuardedSettingsWindowPresenter =
            RecoveryGuardedSettingsWindowPresenter(
                presenter: settingsWindowPresenter,
                gate: startupPresentationGate
            )
        let onboardingCoordinator = OnboardingCoordinator(
            preferenceStore: onboardingPreferenceStore,
            settingsWindowPresenter: recoveryGuardedSettingsWindowPresenter,
            openCurrentPage: runtime.validatePageURL,
            onFinish: runtime.suppressAutomaticCurrentPageSetup,
            makeWindowPresenter: { openPage, completion, openSettings in
                AppWindowFactory.makeOnboarding(
                    globalShortcut: runtime.globalShortcut,
                    pageURLInputState: runtime.pageURLInputState,
                    onPinPage: openPage,
                    onComplete: completion,
                    onOpenSettings: openSettings
                )
            }
        )
        let startupRecoveryActionRelay = StartupRecoveryActionRelay()
        let storageRecoveryController: StorageRecoveryController?
        let storageRecoveryPresenter: (any AppWindowPresenting)?
        if let recoveryContext {
            let controller = StorageRecoveryController(
                context: recoveryContext,
                continueWithoutSaving: startupRecoveryActionRelay.continueWithoutSaving,
                requestTermination: { NSApp.terminate(nil) }
            )
            storageRecoveryController = controller
            storageRecoveryPresenter = AppWindowFactory.makeStorageRecovery(
                controller: controller,
                closeRequestHandler: controller.continueWithoutSaving
            )
        } else {
            storageRecoveryController = nil
            storageRecoveryPresenter = nil
        }
        let startupRecoveryCoordinator = StartupRecoveryCoordinator(
            recoveryRequired: recoveryContext != nil,
            gate: startupPresentationGate,
            recoveryPresenter: storageRecoveryPresenter,
            showOnboardingIfNeeded: onboardingCoordinator.showIfNeeded,
            showCurrentPageSetup: runtime.presentCurrentPageSetup
        )
        startupRecoveryActionRelay.handler =
            startupRecoveryCoordinator.continueWithoutSaving
        let statusItemController = StatusItemController(
            runtime: runtime,
            commandModel: commandModel,
            panelSizeController: panelSizeController,
            overlayAppearanceController: overlayAppearanceController
        )
        runtime.publishStatusItemSession(
            sessionState: webSession.state,
            loginState: webSession.browserLoginState
        )
        statusItemAppearanceCancellable = webSession.objectWillChange.sink {
            [weak runtime, weak webSession] in
            Task { @MainActor in
                guard let runtime, let webSession else { return }
                runtime.publishStatusItemSession(
                    sessionState: webSession.state,
                    loginState: webSession.browserLoginState
                )
            }
        }
        actionRelay.settingsWindowPresenter = recoveryGuardedSettingsWindowPresenter
        actionRelay.gettingStartedAction = { [weak onboardingCoordinator] in
            onboardingCoordinator?.show()
        }
        runtime.bind(settingsWindowPresenter: recoveryGuardedSettingsWindowPresenter)
        runtime.bindPersistentStoreRecoveryAction(
            startupRecoveryCoordinator.showRecoveryOptions
        )
        panelSizeController.onManagePanelSizes = {
            actionRelay.showSettings()
        }

        self.runtime = runtime
        self.onboardingCoordinator = onboardingCoordinator
        self.startupRecoveryCoordinator = startupRecoveryCoordinator
        self.settingsWindowPresenter = settingsWindowPresenter
        self.recoveryGuardedSettingsWindowPresenter =
            recoveryGuardedSettingsWindowPresenter
        self.storageRecoveryController = storageRecoveryController
        self.storageRecoveryPresenter = storageRecoveryPresenter
        self.statusItemController = statusItemController
        self.updaterController = updaterController
        self.panelSizeController = panelSizeController
        self.panelPositionController = panelPositionController
        self.overlayAppearanceController = overlayAppearanceController
        self.connectivityMonitor = connectivityMonitor
        self.webSession = webSession
        self.scratchpadController = scratchpadController
        self.webKitCacheMaintenance = webKitCacheMaintenance
        self.allowsBackgroundLaunchPrewarm = allowsBackgroundLaunchPrewarm
        self.agentStreamingService = agentStreamingService
        self.agentStreamNotificationDelegate = agentStreamNotificationDelegate
        // Page switches save the outgoing page's scroll position; quitting has to save the
        // active page itself so the next launch opens at the same spot.
        saveActivePageRestoration = { [weak webSession] in
            guard let pageRepository,
                  let restoration = webSession?.captureActivePageRestoration()
            else {
                return
            }
            _ = try? await pageRepository.saveRestoration(restoration)
        }
        runtime.onStashedLaunchRestored = { [weak self] in
            self?.markStashedLaunchRestored()
        }
        runtime.onWorkingSetSnapshot = { [weak webSession] snapshot in
            Self.syncWorkingSet(snapshot, in: webSession)
        }
        runtime.onPageVisitPersisted = { [weak webSession] in
            Self.retainWorkingSetSnapshots(
                in: webSession,
                from: pageRepository
            )
        }
    }

    private static func retainWorkingSetSnapshots(
        in webSession: NotionWebSession?,
        from pageRepository: PageRepository?
    ) {
        guard let webSession, let pageRepository else { return }
        Task { @MainActor [weak webSession] in
            guard let webSession else { return }
            guard let snapshot = try? await pageRepository.workingSet() else { return }
            Self.syncWorkingSet(snapshot, in: webSession)
        }
    }

    private static func syncWorkingSet(
        _ snapshot: PageWorkingSetSnapshot,
        in webSession: NotionWebSession?
    ) {
        guard let webSession else { return }
        let policy = PageWorkingSetPolicy.standard
        let retainedIDs = policy.retainedRestorationIDs(
            pinnedPages: snapshot.pinnedPages,
            recentPages: snapshot.recentPages
        )
        webSession.evictInteractionSnapshots(retaining: retainedIDs)
        let hotPoolIDs = policy.hotWebViewPoolIDs(
            pinnedPages: snapshot.pinnedPages,
            recentPages: snapshot.recentPages
        )
        webSession.updateHotPoolPageIDs(hotPoolIDs)
    }
}

@MainActor
private final class StartupRecoveryActionRelay {
    var handler: @MainActor () -> Void = {}

    func continueWithoutSaving() {
        handler()
    }
}

@MainActor
private final class PiPRecentPageSelectionRelay {
    var handler: (PiPRecentPageSelection) -> Void = { _ in }
    var currentPageProvider: () -> NotionPageReference? = { nil }

    func perform(_ selection: PiPRecentPageSelection) {
        handler(selection)
    }

    func currentPage() -> NotionPageReference? {
        currentPageProvider()
    }
}

@MainActor
private final class SwitchToPageIDRelay {
    var handler: (String) -> Void = { _ in }

    func perform(_ pageID: String) {
        handler(pageID)
    }
}

@MainActor
final class NotionPageDropRelay {
    var handler: (NotionPageDrop) -> Void = { _ in }

    func perform(_ drop: NotionPageDrop) {
        handler(drop)
    }
}

@MainActor
final class NotionPageDropComposition {
    let stashHandle: PiPStashHandleController

    private let relay = NotionPageDropRelay()

    init(
        recentPagesController: PiPRecentPagesShelfController? = nil,
        onSelectRecentPage: @escaping @MainActor (PiPRecentPageSelection) -> Void = { _ in },
        dropTitleProvider: (any NotionPageDropTitleProviding)? = nil,
        makeStashHandle: (
            (
                (any NotionPageDropTitleProviding)?,
                @escaping @MainActor (NotionPageDrop) -> Void
            ) -> PiPStashHandleController
        )? = nil
    ) {
        if let makeStashHandle {
            stashHandle = makeStashHandle(dropTitleProvider, relay.perform)
        } else {
            stashHandle = PiPStashHandleController(
                recentPagesController: recentPagesController,
                onSelectRecentPage: onSelectRecentPage,
                dropTitleProvider: dropTitleProvider,
                onDropNotionPage: relay.perform
            )
        }
    }

    func bind(to runtime: AppRuntime) {
        relay.handler = { [weak runtime] drop in
            runtime?.activate(page: drop.page, source: .edgeHandleDrop)
        }
    }
}
