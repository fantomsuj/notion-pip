import Observation
import Sparkle

/// Owns Sparkle's standard user interface and update lifecycle for Perch.
@MainActor
final class AppUpdaterController {
    let reminder = ScheduledUpdateReminder()
    private let updaterController: SPUStandardUpdaterController

    init(startingUpdater: Bool = false) {
        updaterController = SPUStandardUpdaterController(
            startingUpdater: startingUpdater,
            updaterDelegate: nil,
            userDriverDelegate: reminder
        )
    }

    var canCheckForUpdates: Bool {
        updaterController.updater.canCheckForUpdates
    }

    func start() {
        updaterController.startUpdater()
    }

    func checkForUpdates() {
        updaterController.checkForUpdates(nil)
    }
}

@MainActor
@Observable
final class ScheduledUpdateReminder: NSObject, @preconcurrency SPUStandardUserDriverDelegate {
    private(set) var isPending = false
    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState
    ) {
        willShowUpdate(userInitiated: state.userInitiated)
    }

    func willShowUpdate(userInitiated: Bool) {
        isPending = !userInitiated
    }

    func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
        isPending = false
    }

    func standardUserDriverWillFinishUpdateSession() {
        isPending = false
    }
}
