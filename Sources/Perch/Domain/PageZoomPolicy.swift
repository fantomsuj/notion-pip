import Foundation

/// Value-semantic zoom rules for the embedded live `WKWebView`.
///
/// Zoom levels are clamped to a bounded set of discrete steps so keyboard
/// shortcuts (`⌘+`, `⌘-`, `⌘0`) stay predictable and never push Notion or a
/// custom pinned URL into an unreadable state.
enum PageZoomPolicy: Sendable {
    static let defaultZoom: Double = 1.0
    static let minimumZoom: Double = 0.50
    static let maximumZoom: Double = 2.00
    static let equalityTolerance: Double = 0.001

    /// Discrete zoom steps. One `⌘-` step from `100%` lands at `85%`, which
    /// matches a comfortable reading scale in a narrow vertical PiP panel.
    static let steps: [Double] = [
        0.50,
        0.67,
        0.75,
        0.85,
        1.00,
        1.15,
        1.25,
        1.50,
        1.75,
        2.00,
    ]

    static func clamped(_ zoom: Double) -> Double {
        guard zoom.isFinite else { return defaultZoom }
        return min(maximumZoom, max(minimumZoom, zoom))
    }

    static func isDefault(_ zoom: Double) -> Bool {
        abs(clamped(zoom) - defaultZoom) < equalityTolerance
    }

    static func zoomIn(from current: Double) -> Double {
        let normalized = clamped(current)
        if let next = steps.first(where: { $0 > normalized + equalityTolerance }) {
            return next
        }
        return maximumZoom
    }

    static func zoomOut(from current: Double) -> Double {
        let normalized = clamped(current)
        if let previous = steps.last(where: { $0 < normalized - equalityTolerance }) {
            return previous
        }
        return minimumZoom
    }

    static func percentageLabel(for zoom: Double) -> String {
        "\(Int((clamped(zoom) * 100).rounded()))%"
    }

    static func destinationKey(pageID: String) -> String {
        "notion:\(pageID.lowercased())"
    }

    static func destinationKey(customURL: CustomPinnedURL) -> String {
        "custom:\(customURL.id)"
    }
}
