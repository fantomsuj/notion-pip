import AppKit
import SwiftUI

struct SettingsView: View {
    private static let privacyURLString =
        "https://github.com/fantomsuj/notion-pip/blob/master/docs/PRIVACY.md"
    private static let supportURLString =
        "https://github.com/fantomsuj/notion-pip/issues/new"
    private static let installationURLString =
        "https://github.com/fantomsuj/notion-pip/blob/master/docs/SUPPORT.md"

    @ObservedObject var runtime: AppRuntime
    @ObservedObject var panelSizeController: PanelSizeController
    @ObservedObject var launchAtLoginService: LaunchAtLoginService
    @ObservedObject var agentStreamingService: AgentStreamingService
    @ObservedObject var analytics: AnalyticsService

    var body: some View {
        ScrollView {
            Form {
                Section("Current Page") {
                    PageURLInputView(
                        state: runtime.pageURLInputState,
                        onSubmit: { _ = runtime.validatePageURL() }
                    )
                    if let customURL = runtime.activeCustomURL {
                        LabeledContent("Open page", value: customURL.displayTitle)
                        Text("Custom pin (Beta). Your last Notion page stays saved.")
                            .font(.caption)
                            .foregroundStyle(DesignTokens.Colors.secondaryText)
                    } else if let activePage = runtime.activePage {
                        LabeledContent(
                            "Open page",
                            value: activePage.displayTitle ?? activePage.canonicalURL.absoluteString)
                    } else {
                        Text("No page is open in Perch yet.")
                            .foregroundStyle(DesignTokens.Colors.secondaryText)
                    }
                }

                CustomPinnedURLSettingsView(runtime: runtime)

                Section("Panel Sizes") {
                    PanelSizeSettingsView(controller: panelSizeController)
                }

                Section("Global Shortcut") {
                    GlobalShortcutRecorderView(runtime: runtime)
                    Toggle(
                        "Press and hold to peek (Experimental)",
                        isOn: Binding(
                            get: { runtime.holdToPeekEnabled },
                            set: { enabled in
                                runtime.setHoldToPeekEnabled(enabled)
                                analytics.recordSettingChanged(.holdToPeek, enabled: enabled)
                            }
                        )
                    )
                    Text(
                        runtime.holdToPeekEnabled
                            ? "Hold to peek. Double-press to keep the panel open. Turn this off if shortcut timing feels unpredictable."
                            : "Show or hide the panel as soon as the shortcut is pressed."
                    )
                    .font(.caption)
                    .foregroundStyle(DesignTokens.Colors.secondaryText)

                    Toggle(
                        "Show stash handle at screen edge",
                        isOn: Binding(
                            get: { !runtime.stashHandleHidden },
                            set: { isVisible in
                                runtime.setStashHandleHidden(!isVisible)
                                analytics.recordSettingChanged(.stashHandle, enabled: isVisible)
                            }
                        )
                    )
                    Text(
                        "When off, Perch simply appears and disappears where it is instead of tucking into a handle at the screen edge. Use the global shortcut or the menu bar to bring it back."
                    )
                    .font(.caption)
                    .foregroundStyle(DesignTokens.Colors.secondaryText)
                }

                Section("Menu Bar") {
                    Toggle(
                        "Show Perch in the menu bar",
                        isOn: Binding(
                            get: { runtime.savedMenuBarIconVisibility },
                            set: { isVisible in
                                runtime.setMenuBarIconVisibility(isVisible)
                                analytics.recordSettingChanged(.menuBarIcon, enabled: isVisible)
                            }
                        )
                    )

                    if runtime.isMenuBarIconVisibilityForced {
                        Text("The menu-bar icon is temporarily visible because the global shortcut is unavailable. Retry the shortcut to return to your saved setting.")
                            .font(.caption)
                            .foregroundStyle(DesignTokens.Colors.secondaryText)
                    }
                }

                Section("Local Agents") {
                    Toggle(
                        "Allow local agents",
                        isOn: Binding(
                            get: { agentStreamingService.isEnabled },
                            set: { enabled in
                                agentStreamingService.setEnabled(enabled)
                                analytics.recordSettingChanged(.localAgents, enabled: enabled)
                            }
                        )
                    )

                    Text(
                        "Lets coding agents on this Mac stream Markdown into Perch over a loopback-only listener. Agents never write to Notion by themselves—you click where the note should go, then press Accept. Same-user processes that can read the discovery file can authenticate."
                    )
                    .font(.caption)
                    .foregroundStyle(DesignTokens.Colors.secondaryText)

                    switch agentStreamingService.state {
                    case .disabled:
                        EmptyView()
                    case .starting:
                        Label("Starting local listener…", systemImage: "hourglass")
                            .font(.caption)
                            .foregroundStyle(DesignTokens.Colors.secondaryText)
                    case let .ready(baseURL):
                        LabeledContent("Status", value: "Ready")
                        Text(baseURL)
                            .font(.caption.monospaced())
                            .foregroundStyle(DesignTokens.Colors.secondaryText)
                            .textSelection(.enabled)
                        Button("Copy Connection Details") {
                            _ = agentStreamingService.copyConnectionDetails()
                        }
                        Menu("Install Agent Skill") {
                            ForEach(AgentSkillTarget.allCases) { target in
                                Button("For \(target.displayName)") {
                                    _ = agentStreamingService.installAgentSkill(for: target)
                                }
                            }
                        }
                    case let .failed(message):
                        Label(message, systemImage: "exclamationmark.circle")
                            .font(.caption)
                            .foregroundStyle(DesignTokens.Colors.error)
                        Button("Retry") {
                            agentStreamingService.retry()
                        }
                    }

                    if let skillInstallMessage = agentStreamingService.skillInstallMessage {
                        Text(skillInstallMessage)
                            .font(.caption)
                            .foregroundStyle(DesignTokens.Colors.secondaryText)
                    }
                }

                Section("Launch at Login") {
                    Toggle(
                        "Launch Perch at login",
                        isOn: Binding(
                            get: { launchAtLoginService.isRegistered },
                            set: { enabled in
                                launchAtLoginService.setEnabled(enabled)
                                analytics.recordSettingChanged(.launchAtLogin, enabled: enabled)
                            }
                        )
                    )

                    switch launchAtLoginService.state {
                    case .requiresApproval:
                        Text(
                            "Perch is registered, but macOS requires your approval before it can launch at login. Allow it in System Settings → General → Login Items & Extensions."
                        )
                        .font(.caption)
                        .foregroundStyle(DesignTokens.Colors.secondaryText)
                        Button("Open Login Items Settings") {
                            launchAtLoginService.openSystemSettings()
                        }
                    case .unavailable:
                        Text(
                            "macOS could not find a current login item registration. Turn this setting on to register this app. If registration fails, quit and reopen Perch from its app bundle and try again."
                        )
                        .font(.caption)
                        .foregroundStyle(DesignTokens.Colors.secondaryText)
                    case .unregistered, .registered:
                        EmptyView()
                    }

                    if let failureMessage = launchAtLoginService.failureMessage {
                        Label(failureMessage, systemImage: "exclamationmark.circle")
                            .font(.caption)
                            .foregroundStyle(DesignTokens.Colors.error)
                    }
                }

                if analytics.isAvailable {
                    Section("Privacy") {
                        Toggle(
                            "Share anonymous usage data",
                            isOn: Binding(
                                get: { analytics.isEnabled },
                                set: { analytics.setEnabled($0) }
                            )
                        )
                        Text(
                            "Helps improve Perch by counting things like launches, showing and hiding the panel, settings changes, and crashes, with a random ID that isn't tied to you. Perch never sends page titles, URLs, page content, or anything about your Notion account. Turning this off stops sending and deletes the ID."
                        )
                        .font(.caption)
                        .foregroundStyle(DesignTokens.Colors.secondaryText)
                    }
                }

                if !runtime.serviceHealth.isHealthy {
                    Section("Service Health") {
                        ServiceHealthView(runtime: runtime)
                    }
                }

                Section("Service Status") {
                    LabeledContent(
                        "Current-page saving",
                        value: runtime.serviceHealth.issues.contains(.pinnedPagePersistenceUnavailable)
                            ? "Needs attention" : "Ready")
                }

                Section("About") {
                    let metadata = AppMetadata.current
                    LabeledContent("Application") {
                        PerchIdentityLabel(title: "Perch")
                    }
                    LabeledContent("Version", value: metadata.versionAndBuild)
                    LabeledContent("Requires macOS", value: metadata.minimumSystemVersion)
                    if let privacyURL = URL(string: Self.privacyURLString) {
                        Link("Privacy Policy", destination: privacyURL)
                    }
                    if let supportURL = URL(string: Self.supportURLString) {
                        Link("Support and Feedback", destination: supportURL)
                    }
                    if let installationURL = URL(string: Self.installationURLString) {
                        Link("Installation and Uninstall Help", destination: installationURL)
                    }
                    Text(
                        "The app runs as an accessory with optional menu-bar presence and keeps credentials out of page URLs and logs."
                    )
                    .font(.caption)
                    .foregroundStyle(DesignTokens.Colors.secondaryText)
                    if let copyright = metadata.copyright {
                        Text(copyright)
                            .font(.caption)
                            .foregroundStyle(DesignTokens.Colors.secondaryText)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .padding(DesignTokens.Spacing.container)
        .frame(minWidth: 440, minHeight: 420)
        .disablesAnimationOnColorSchemeChange()
        .onAppear {
            launchAtLoginService.refresh()
        }
        .onChange(of: runtime.customPinnedURLsEnabled) { _, enabled in
            analytics.recordSettingChanged(.customPinnedURLs, enabled: enabled)
        }
        .onChange(of: runtime.globalShortcut) { _, _ in
            analytics.record(.globalShortcutChanged)
        }
        .onReceive(
            NotificationCenter.default.publisher(
                for: NSApplication.didBecomeActiveNotification
            )
        ) { _ in
            launchAtLoginService.refresh()
        }
    }
}
