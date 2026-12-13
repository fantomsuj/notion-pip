import SwiftUI

struct ReferenceOverlaySettingsView: View {
    @ObservedObject var controller: PanelOverlayAppearanceController
    @ObservedObject var webSession: NotionWebSession

    var body: some View {
        Section("Reference Overlay") {
            Toggle(
                "Compact PiP layout",
                isOn: Binding(
                    get: { controller.preferences.compactPiPModeEnabled },
                    set: { controller.setCompactPiPModeEnabled($0) }
                )
            )
            Text(
                "Trims Notion side margins and softens its top bar when the panel is \(NotionCompactPiPStyle.maxWidthPoints) pt wide or narrower. Hover the top bar or widen the panel to restore full chrome."
            )
            .font(.caption)
            .foregroundStyle(DesignTokens.Colors.secondaryText)

            Toggle(
                "Dim panel when unfocused",
                isOn: Binding(
                    get: { controller.preferences.inactiveDimmingEnabled },
                    set: { controller.setInactiveDimmingEnabled($0) }
                )
            )
            Text(
                "Softens the panel while you work in other apps. Hovering or focusing Perch restores full brightness."
            )
            .font(.caption)
            .foregroundStyle(DesignTokens.Colors.secondaryText)

            if controller.preferences.inactiveDimmingEnabled {
                LabeledContent("Unfocused opacity") {
                    HStack(spacing: DesignTokens.Spacing.control) {
                        Slider(
                            value: Binding(
                                get: { controller.preferences.inactiveOpacity },
                                set: { controller.setInactiveOpacity($0) }
                            ),
                            in: PanelOverlayPreferences.minimumInactiveOpacity...PanelOverlayPreferences.maximumInactiveOpacity
                        )
                        .frame(width: 140)
                        .accessibilityLabel("Unfocused panel opacity")
                        Text(
                            PanelOverlayPreferences.percentageLabel(
                                for: controller.preferences.inactiveOpacity
                            )
                        )
                        .monospacedDigit()
                        .foregroundStyle(DesignTokens.Colors.secondaryText)
                        .frame(width: 40, alignment: .trailing)
                    }
                }
            }

            Toggle(
                "Ghost Mode (click-through)",
                isOn: Binding(
                    get: { controller.isGhostModeEnabled },
                    set: { controller.setGhostModeEnabled($0, focusOnExit: !$0) }
                )
            )
            .disabled(!controller.isPanelVisible)
            Text(
                "Lets mouse clicks and scrolling pass straight through Perch to the app underneath. Hold Option while pointing at Perch to interact or exit, or toggle it from the menu bar."
            )
            .font(.caption)
            .foregroundStyle(DesignTokens.Colors.secondaryText)

            LabeledContent("Ghost opacity") {
                HStack(spacing: DesignTokens.Spacing.control) {
                    Slider(
                        value: Binding(
                            get: { controller.preferences.ghostOpacity },
                            set: { controller.setGhostOpacity($0) }
                        ),
                        in: PanelOverlayPreferences.minimumGhostOpacity...PanelOverlayPreferences.maximumGhostOpacity
                    )
                    .frame(width: 140)
                    .accessibilityLabel("Ghost Mode opacity")
                    Text(
                        PanelOverlayPreferences.percentageLabel(
                            for: controller.preferences.ghostOpacity
                        )
                    )
                    .monospacedDigit()
                    .foregroundStyle(DesignTokens.Colors.secondaryText)
                    .frame(width: 40, alignment: .trailing)
                }
            }

            if webSession.canZoom {
                LabeledContent("Current page zoom") {
                    HStack(spacing: DesignTokens.Spacing.compact) {
                        Button("−") {
                            webSession.zoomOut()
                        }
                        .accessibilityLabel("Zoom out")
                        .help("Zoom Out (⌘-)")
                        .disabled(webSession.currentPageZoom <= PageZoomPolicy.minimumZoom + PageZoomPolicy.equalityTolerance)

                        Text(PageZoomPolicy.percentageLabel(for: webSession.currentPageZoom))
                            .monospacedDigit()
                            .frame(minWidth: 44)

                        Button("+") {
                            webSession.zoomIn()
                        }
                        .accessibilityLabel("Zoom in")
                        .help("Zoom In (⌘+)")
                        .disabled(webSession.currentPageZoom >= PageZoomPolicy.maximumZoom - PageZoomPolicy.equalityTolerance)

                        if !PageZoomPolicy.isDefault(webSession.currentPageZoom) {
                            Button("Reset") {
                                webSession.resetZoom()
                            }
                            .accessibilityLabel("Reset page zoom to 100%")
                            .help("Actual Size (⌘0)")
                        }
                    }
                }
                Text("Zoom is remembered per Notion page and custom pin. Use ⌘+, ⌘-, and ⌘0 while Perch is focused.")
                    .font(.caption)
                    .foregroundStyle(DesignTokens.Colors.secondaryText)
            }
        }
    }
}
