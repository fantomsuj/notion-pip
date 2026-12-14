import Foundation

/// A usage event Perch may send when anonymous usage data is turned on.
///
/// Every property comes from a fixed set of cases defined here, never from a
/// page, a URL, a title, or anything typed into Notion. Adding an event means
/// adding a case, which keeps what leaves the Mac reviewable in one file.
enum AnalyticsEvent: Equatable, Sendable {
    case appLaunched
    /// The previous run ended without a normal quit: a crash, a force quit, or
    /// the process being killed. `previousVersion` is Perch's own version string.
    case appUncleanExit(previousVersion: String)
    case panelShown
    case panelHidden
    case settingChanged(AnalyticsSetting, enabled: Bool)
    case globalShortcutChanged
    case webRendererTerminated(AnalyticsRendererSlot)

    var name: String {
        switch self {
        case .appLaunched: "app_launched"
        case .appUncleanExit: "app_unclean_exit"
        case .panelShown: "panel_shown"
        case .panelHidden: "panel_hidden"
        case .settingChanged: "setting_changed"
        case .globalShortcutChanged: "global_shortcut_changed"
        case .webRendererTerminated: "web_renderer_terminated"
        }
    }

    var properties: [String: AnalyticsValue] {
        switch self {
        case .appLaunched, .panelShown, .panelHidden, .globalShortcutChanged:
            [:]
        case let .appUncleanExit(previousVersion):
            ["previous_version": .string(previousVersion)]
        case let .settingChanged(setting, enabled):
            ["setting": .string(setting.rawValue), "enabled": .bool(enabled)]
        case let .webRendererTerminated(slot):
            ["slot": .string(slot.rawValue)]
        }
    }
}

/// Settings whose on/off changes are counted. Only the setting's name and its
/// new on/off value are sent.
enum AnalyticsSetting: String, CaseIterable, Sendable {
    case holdToPeek = "hold_to_peek"
    case stashHandle = "stash_handle"
    case menuBarIcon = "menu_bar_icon"
    case localAgents = "local_agents"
    case launchAtLogin = "launch_at_login"
    case customPinnedURLs = "custom_pinned_urls"
}

/// Which web view's renderer ended: the one on screen or a warm background one.
enum AnalyticsRendererSlot: String, Sendable {
    case active
    case pooled
}

/// A property value. There is deliberately no case for arbitrary data.
enum AnalyticsValue: Equatable, Sendable, Encodable {
    case string(String)
    case bool(Bool)

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .string(value): try container.encode(value)
        case let .bool(value): try container.encode(value)
        }
    }
}
