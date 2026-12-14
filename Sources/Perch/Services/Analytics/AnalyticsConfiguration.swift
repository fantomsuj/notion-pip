import Foundation

/// Where analytics go. Read from the app's Info.plist, which the build scripts
/// fill from `Support/Analytics.env`. With no project key the app never
/// creates an analytics client and makes no analytics requests at all.
struct AnalyticsConfiguration: Equatable, Sendable {
    static let apiKeyInfoKey = "PerchAnalyticsAPIKey"
    static let hostInfoKey = "PerchAnalyticsHost"
    static let defaultHost = "https://us.i.posthog.com"

    /// PostHog's public project key (`phc_…`). It can only send events, so it
    /// is safe to ship in the app, like the Sparkle public key.
    let apiKey: String
    let batchURL: URL

    init?(apiKey: String?, host: String?) {
        guard let apiKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines),
              apiKey.hasPrefix("phc_"), apiKey.count > 8
        else {
            return nil
        }
        let hostString = host?.trimmingCharacters(in: .whitespacesAndNewlines)
            .nonEmpty ?? Self.defaultHost
        var base = hostString
        while base.hasSuffix("/") {
            base.removeLast()
        }
        guard let batchURL = URL(string: base + "/batch/"),
              batchURL.scheme == "https",
              batchURL.host?.isEmpty == false
        else {
            return nil
        }
        self.apiKey = apiKey
        self.batchURL = batchURL
    }

    init?(infoDictionary: [String: Any]) {
        self.init(
            apiKey: infoDictionary[Self.apiKeyInfoKey] as? String,
            host: infoDictionary[Self.hostInfoKey] as? String
        )
    }
}

/// Facts about this copy of Perch sent with every event.
struct AnalyticsContext: Equatable, Sendable {
    let appVersion: String
    let appBuild: String
    /// Major and minor only, such as "15.2".
    let osVersion: String
    let isDeveloperBuild: Bool

    init(appVersion: String, appBuild: String, osVersion: String, isDeveloperBuild: Bool) {
        self.appVersion = appVersion
        self.appBuild = appBuild
        self.osVersion = osVersion
        self.isDeveloperBuild = isDeveloperBuild
    }

    init(
        infoDictionary: [String: Any],
        operatingSystemVersion: OperatingSystemVersion,
        isDeveloperBuild: Bool
    ) {
        appVersion = (infoDictionary["CFBundleShortVersionString"] as? String)?.nonEmpty ?? "unknown"
        appBuild = (infoDictionary["CFBundleVersion"] as? String)?.nonEmpty ?? "unknown"
        osVersion = "\(operatingSystemVersion.majorVersion).\(operatingSystemVersion.minorVersion)"
        self.isDeveloperBuild = isDeveloperBuild
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
