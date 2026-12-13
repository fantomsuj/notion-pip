import AppKit

@MainActor
enum AppKitCommandMenuFactory {
    static let resetPanelSizeMarker = "panel-size:reset"
    static let managePanelSizesMarker = "panel-size:manage"
    static let toggleGhostModeMarker = "overlay:ghost-mode"
    static let toggleCompactPiPModeMarker = "overlay:compact-pip"

    static func makeStatusItemMenu(
        commandModel: AppCommandModel,
        contextualCommand: StatusMenuContextCommand,
        panelSizeController: PanelSizeController? = nil,
        overlayAppearanceController: PanelOverlayAppearanceController? = nil
    ) -> NSMenu {
        let menu = make(
            commandModel: commandModel,
            panelSizeController: panelSizeController,
            overlayAppearanceController: overlayAppearanceController
        )
        menu.insertItem(.separator(), at: 0)
        let contextualItem = NSMenuItem(
            title: contextualCommand.title,
            action: nil,
            keyEquivalent: ""
        )
        contextualItem.tag = contextualCommand.menuItemTag
        menu.insertItem(contextualItem, at: 0)
        return menu
    }

    static func make(
        commandModel: AppCommandModel,
        panelSizeController: PanelSizeController? = nil,
        overlayAppearanceController: PanelOverlayAppearanceController? = nil
    ) -> NSMenu {
        let menu = NSMenu(title: "Perch")
        menu.autoenablesItems = false
        for (groupIndex, group) in commandModel.groups.enumerated() {
            if groupIndex > 0 {
                menu.addItem(.separator())
            }
            for command in group.commands {
                let item = NSMenuItem(
                    title: command.title,
                    action: nil,
                    keyEquivalent: command.keyEquivalent
                )
                item.keyEquivalentModifierMask = command.modifierMask
                item.isEnabled = command.isEnabled
                item.tag = command.id.rawValue
                menu.addItem(item)
            }
        }
        if let overlayAppearanceController {
            menu.addItem(.separator())
            let compactItem = NSMenuItem(
                title: "Compact PiP Layout",
                action: nil,
                keyEquivalent: ""
            )
            compactItem.isEnabled = true
            compactItem.state = overlayAppearanceController.preferences.compactPiPModeEnabled
                ? .on : .off
            compactItem.representedObject = toggleCompactPiPModeMarker
            menu.addItem(compactItem)

            let ghostItem = NSMenuItem(
                title: "Ghost Mode",
                action: nil,
                keyEquivalent: "g"
            )
            ghostItem.keyEquivalentModifierMask = [.command, .option]
            ghostItem.isEnabled = overlayAppearanceController.isPanelVisible
            ghostItem.state = overlayAppearanceController.isGhostModeEnabled ? .on : .off
            ghostItem.representedObject = toggleGhostModeMarker
            menu.addItem(ghostItem)
        }
        if let panelSizeController {
            menu.addItem(.separator())
            menu.addItem(panelSizeMenuItem(controller: panelSizeController))
        }
        return menu
    }

    private static func panelSizeMenuItem(
        controller _: PanelSizeController
    ) -> NSMenuItem {
        let item = NSMenuItem(title: "Panel Size…", action: nil, keyEquivalent: "")
        item.isEnabled = true
        item.representedObject = managePanelSizesMarker
        return item
    }
}
