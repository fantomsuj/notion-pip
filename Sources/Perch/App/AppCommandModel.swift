import AppKit

enum AppCommandID: Int, CaseIterable, Sendable {
    case newNotionPage
    case openScratchpad
    case settings
    case gettingStarted
    case checkForUpdates
    case quit
}

struct AppCommand {
    let id: AppCommandID
    private let resolveTitle: @MainActor () -> String
    @MainActor var title: String { resolveTitle() }
    let keyEquivalent: String
    let modifierMask: NSEvent.ModifierFlags
    private let enabled: @MainActor () -> Bool
    private let action: @MainActor () -> Void

    @MainActor
    var isEnabled: Bool {
        enabled()
    }

    init(
        id: AppCommandID,
        title: @autoclosure @escaping @MainActor () -> String,
        keyEquivalent: String = "",
        modifierMask: NSEvent.ModifierFlags = .command,
        isEnabled: @escaping @MainActor () -> Bool = { true },
        action: @escaping @MainActor () -> Void
    ) {
        self.id = id
        resolveTitle = title
        self.keyEquivalent = keyEquivalent
        self.modifierMask = modifierMask
        enabled = isEnabled
        self.action = action
    }

    @MainActor
    func perform() {
        action()
    }
}

struct AppCommandGroup {
    let commands: [AppCommand]
}

@MainActor
final class AppCommandModel {
    let groups: [AppCommandGroup]

    var commands: [AppCommand] {
        groups.flatMap(\.commands)
    }

    static var noOp: AppCommandModel {
        AppCommandModel(
            newNotionPage: {},
            openScratchpad: {},
            settings: {},
            gettingStarted: {},
            canCheckForUpdates: { false },
            checkForUpdates: {},
            quit: {}
        )
    }

    init(
        newNotionPage: @escaping @MainActor () -> Void,
        openScratchpad: @escaping @MainActor () -> Void = {},
        settings: @escaping @MainActor () -> Void,
        gettingStarted: @escaping @MainActor () -> Void,
        hasPendingUpdate: @escaping @MainActor () -> Bool = { false },
        canCheckForUpdates: @escaping @MainActor () -> Bool,
        checkForUpdates: @escaping @MainActor () -> Void,
        quit: @escaping @MainActor () -> Void
    ) {
        groups = [
            AppCommandGroup(commands: [
                AppCommand(
                    id: .newNotionPage,
                    title: "New Notion Page",
                    keyEquivalent: "n",
                    action: newNotionPage
                ),
                AppCommand(
                    id: .openScratchpad,
                    title: "Offline Scratchpad",
                    keyEquivalent: "n",
                    modifierMask: [.command, .shift],
                    action: openScratchpad
                ),
            ]),
            AppCommandGroup(commands: [
                AppCommand(
                    id: .settings,
                    title: "Settings…",
                    keyEquivalent: ",",
                    action: settings
                ),
                AppCommand(
                    id: .gettingStarted,
                    title: "Getting Started…",
                    action: gettingStarted
                ),
                AppCommand(
                    id: .checkForUpdates,
                    title: hasPendingUpdate() ? "Update Available…" : "Check for Updates…",
                    isEnabled: canCheckForUpdates,
                    action: checkForUpdates
                ),
            ]),
            AppCommandGroup(commands: [
                AppCommand(
                    id: .quit,
                    title: "Quit Perch",
                    keyEquivalent: "q",
                    action: quit
                ),
            ]),
        ]
    }

    func command(for id: AppCommandID) -> AppCommand? {
        commands.first { $0.id == id }
    }

    func perform(_ id: AppCommandID) {
        command(for: id)?.perform()
    }
}
