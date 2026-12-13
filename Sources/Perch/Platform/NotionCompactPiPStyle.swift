import Foundation

/// Compact PiP CSS injected into trusted Notion documents via Perch's isolated
/// `WKContentWorld`.
///
/// Styles apply only when the panel viewport is `<= 520px` wide so wider
/// horizontal or full-screen Notion views keep their native layout untouched.
enum NotionCompactPiPStyle: Sendable {
    static let maxWidthPoints = 520
    static let styleElementID = "perch-compact-pip-style"
    static let rootClassName = "perch-compact-pip"

    static let stylesheet = """
        @media (max-width: \(maxWidthPoints)px) {
          html.\(rootClassName) .notion-frame .layout {
            --margin-width: 18px !important;
          }
          html.\(rootClassName) .notion-frame .notion-page-content,
          html.\(rootClassName) .notion-frame .notion-page-controls {
            padding-left: 18px !important;
            padding-right: 18px !important;
          }
          html.\(rootClassName) .notion-frame .notion-topbar {
            opacity: 0.14;
            transition: opacity 150ms ease;
          }
          html.\(rootClassName) .notion-frame .notion-topbar:hover,
          html.\(rootClassName) .notion-frame .notion-topbar:focus-within,
          html.\(rootClassName) .notion-frame .notion-topbar:has([aria-expanded="true"]) {
            opacity: 1;
          }
        }
        @media (prefers-reduced-motion: reduce) {
          html.\(rootClassName) .notion-frame .notion-topbar {
            transition: none !important;
          }
        }
        """

    /// Returns a self-contained script safe to run in `NotionBridgeContentWorld`
    /// that enables or disables Compact PiP CSS on trusted Notion hosts only.
    static func applyScript(enabled: Bool) -> String {
        let hosts = NotionScriptMessageOrigin.trustedHosts.sorted()
            .map { "'\($0)'" }
            .joined(separator: ", ")
        let encodedCSS = jsonStringLiteral(stylesheet)
        let enabledLiteral = enabled ? "true" : "false"
        return """
            (() => {
              if (window.location.protocol !== 'https:' ||
                  ![\(hosts)].includes(window.location.hostname.toLowerCase())) {
                return false;
              }
              const root = document.documentElement;
              if (!root) return false;
              const styleID = '\(styleElementID)';
              const className = '\(rootClassName)';
              const existing = document.getElementById(styleID);
              if (\(enabledLiteral)) {
                const style = existing || document.createElement('style');
                style.id = styleID;
                style.textContent = \(encodedCSS);
                if (!style.isConnected) {
                  (document.head || root).appendChild(style);
                }
                root.classList.add(className);
              } else {
                root.classList.remove(className);
                existing?.remove();
              }
              return true;
            })();
            """
    }

    private static func jsonStringLiteral(_ value: String) -> String {
        guard let data = try? JSONEncoder().encode(value),
              let encoded = String(data: data, encoding: .utf8)
        else {
            return "\"\""
        }
        return encoded
    }
}
