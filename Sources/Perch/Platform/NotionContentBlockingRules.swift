import Foundation
import OSLog
import WebKit

/// WebKit content-blocking rules that strip third-party telemetry, analytics,
/// session-replay scripts, ad pixels, and support widgets from Notion pages
/// while explicitly allowlisting core Notion and AWS asset/API hosts.
enum NotionContentBlockingRules {
    /// Bump the version suffix whenever `blockedHosts` or `allowlistedHosts` changes
    /// so `WKContentRuleListStore` compiles the updated ruleset instead of reusing
    /// a stale cached bytecode blob.
    static let ruleListIdentifier = "com.fantomsuj.Perch.notion-content-blocker.v1"

    /// Notion document domains where third-party blocking rules apply. Scoping
    /// with `if-domain` leaves custom pinned URLs untouched.
    static let notionDocumentDomains: [String] = [
        "*notion.so",
        "*notion.com",
    ]

    /// Third-party analytics, session-replay, support-widget, error-beacon, and
    /// marketing-pixel hosts blocked when loaded as third-party subresources by
    /// Notion pages.
    static let blockedHosts: [String] = [
        // Support & chat widgets
        "intercom.io",
        "intercomcdn.com",
        "intercomassets.com",
        "zendesk.com",
        "zdassets.com",
        "drift.com",
        "driftt.com",
        // Product analytics & telemetry
        "segment.io",
        "segment.com",
        "amplitude.com",
        "mixpanel.com",
        "heapanalytics.com",
        "statsigapi.net",
        "statsig.com",
        "launchdarkly.com",
        "posthog.com",
        "pendo.io",
        "rudderlabs.com",
        "clearbit.com",
        "mutinyhq.com",
        "6sc.co",
        // Session replay, RUM & error beacons
        "datadoghq.com",
        "sentry.io",
        "fullstory.com",
        "hotjar.com",
        "hotjar.io",
        "logrocket.com",
        "lr-ingest.io",
        "splunkcloud.com",
        "bugsnag.com",
        "newrelic.com",
        "nr-data.net",
        // Ad pixels & marketing tags
        "googletagmanager.com",
        "google-analytics.com",
        "analytics.google.com",
        "doubleclick.net",
        "googleadservices.com",
        "googlesyndication.com",
        "connect.facebook.net",
        "snap.licdn.com",
        "ads.linkedin.com",
        "ads-twitter.com",
        "analytics.twitter.com",
        "analytics.tiktok.com",
        "bat.bing.com",
        "redditstatic.com",
        "alb.reddit.com",
        "hs-scripts.com",
        "hs-analytics.net",
        "hubspot.com",
        "marketo.net",
        "mktoresp.com",
    ]

    /// Core Notion and AWS asset/API hosts explicitly allowlisted via trailing
    /// `ignore-previous-rules` entries so page content, real-time sync, images,
    /// and signed S3 attachments are never blocked.
    static let allowlistedHosts: [String] = [
        "notion.so",
        "notion.com",
        "notion-static.com",
        "notionusercontent.com",
        "amazonaws.com",
    ]

    private struct Rule: Encodable {
        let trigger: Trigger
        let action: Action
    }

    private struct Trigger: Encodable {
        let urlFilter: String
        let ifDomain: [String]?
        let loadType: [String]?

        enum CodingKeys: String, CodingKey {
            case urlFilter = "url-filter"
            case ifDomain = "if-domain"
            case loadType = "load-type"
        }
    }

    private struct Action: Encodable {
        let type: String
    }

    /// Encoded WebKit Content Blocker JSON payload.
    static let encodedJSON: String = {
        let blockRules = blockedHosts.map { host in
            Rule(
                trigger: Trigger(
                    urlFilter: hostURLFilter(for: host),
                    ifDomain: notionDocumentDomains,
                    loadType: ["third-party"]
                ),
                action: Action(type: "block")
            )
        }
        let allowRules = allowlistedHosts.map { host in
            Rule(
                trigger: Trigger(
                    urlFilter: hostURLFilter(for: host),
                    ifDomain: nil,
                    loadType: nil
                ),
                action: Action(type: "ignore-previous-rules")
            )
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(blockRules + allowRules),
              let json = String(data: data, encoding: .utf8)
        else {
            return "[]"
        }
        return json
    }()

    /// Builds an ASCII-only WebKit-compatible regex (no `|` disjunctions)
    /// matching `host` and any of its subdomains over HTTP or HTTPS.
    /// WebKit normalizes HTTP(S) URLs to include a path/port delimiter after
    /// the host, so terminating with `[:/?#]` prevents suffix-domain spoofing
    /// without using unsupported regex disjunctions.
    static func hostURLFilter(for host: String) -> String {
        let escapedHost = host.replacingOccurrences(of: ".", with: "\\.")
        return "^https?://([a-z0-9-]+\\.)*\(escapedHost)[:/?#]"
    }
}

/// Compiles, caches, and attaches `NotionContentBlockingRules` to WebKit
/// `WKUserContentController` instances.
@MainActor
final class NotionContentBlockerController {
    typealias RuleListLoader = @MainActor (String, String) async throws -> WKContentRuleList

    static let shared = NotionContentBlockerController()

    private static let logger = Logger(
        subsystem: "com.fantomsuj.Perch",
        category: "webkit-content-blocker"
    )

    private let identifier: String
    private let encodedRules: String
    private let loader: RuleListLoader
    private var cachedRuleList: WKContentRuleList?
    private var inFlightLoadTask: Task<WKContentRuleList?, Never>?

    init(
        identifier: String = NotionContentBlockingRules.ruleListIdentifier,
        encodedRules: String = NotionContentBlockingRules.encodedJSON,
        loader: @escaping RuleListLoader = NotionContentBlockerController.defaultLoader
    ) {
        self.identifier = identifier
        self.encodedRules = encodedRules
        self.loader = loader
    }

    /// Warms the compiled rule list in memory so subsequent `WKWebView`
    /// constructions attach it synchronously without waiting for disk lookup.
    func precompile() {
        guard cachedRuleList == nil, inFlightLoadTask == nil else { return }
        _ = startOrReuseLoadTask()
    }

    /// Attaches the compiled content rule list to `userContentController`.
    /// Attaches synchronously if already cached; otherwise attaches as soon as
    /// compilation completes.
    func attach(to userContentController: WKUserContentController) {
        if let cachedRuleList {
            userContentController.add(cachedRuleList)
            return
        }
        let task = startOrReuseLoadTask()
        Task { @MainActor [weak userContentController] in
            guard let ruleList = await task.value, let userContentController else {
                return
            }
            userContentController.add(ruleList)
        }
    }

    /// Loads or compiles the rule list, returning `nil` if WebKit fails so page
    /// loading fails open.
    func loadRuleList() async -> WKContentRuleList? {
        if let cachedRuleList {
            return cachedRuleList
        }
        return await startOrReuseLoadTask().value
    }

    private func startOrReuseLoadTask() -> Task<WKContentRuleList?, Never> {
        if let inFlightLoadTask {
            return inFlightLoadTask
        }
        let identifier = self.identifier
        let encodedRules = self.encodedRules
        let loader = self.loader
        let task = Task<WKContentRuleList?, Never> { @MainActor [weak self] in
            do {
                let ruleList = try await loader(identifier, encodedRules)
                self?.cachedRuleList = ruleList
                self?.inFlightLoadTask = nil
                return ruleList
            } catch {
                Self.logger.error(
                    "Failed to compile Notion content rule list id=\(identifier, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
                self?.inFlightLoadTask = nil
                return nil
            }
        }
        inFlightLoadTask = task
        return task
    }

    private static func defaultLoader(
        identifier: String,
        encodedRules: String
    ) async throws -> WKContentRuleList {
        guard let store = WKContentRuleListStore.default() else {
            throw NSError(
                domain: "com.fantomsuj.Perch.NotionContentBlocker",
                code: 1,
                userInfo: [
                    NSLocalizedDescriptionKey: "WKContentRuleListStore.default() is unavailable.",
                ]
            )
        }
        if let existing = try? await store.contentRuleList(forIdentifier: identifier) {
            return existing
        }
        guard let compiled = try await store.compileContentRuleList(
            forIdentifier: identifier,
            encodedContentRuleList: encodedRules
        ) else {
            throw NSError(
                domain: "com.fantomsuj.Perch.NotionContentBlocker",
                code: 2,
                userInfo: [
                    NSLocalizedDescriptionKey: "WKContentRuleListStore returned nil after compilation.",
                ]
            )
        }
        return compiled
    }
}
