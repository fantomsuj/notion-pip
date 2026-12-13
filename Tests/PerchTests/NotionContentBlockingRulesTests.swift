import Foundation
@testable import Perch
import WebKit
import XCTest

@MainActor
final class NotionContentBlockingRulesTests: XCTestCase {
    func testEncodedRulesContainBlockedAnalyticsAndTrailingNotionAllowlist() throws {
        let data = try XCTUnwrap(NotionContentBlockingRules.encodedJSON.data(using: .utf8))
        let rawRules = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        )

        let expectedCount =
            NotionContentBlockingRules.blockedHosts.count
            + NotionContentBlockingRules.allowlistedHosts.count
        XCTAssertEqual(rawRules.count, expectedCount)

        let blockRules = Array(rawRules.prefix(NotionContentBlockingRules.blockedHosts.count))
        let allowRules = Array(rawRules.suffix(NotionContentBlockingRules.allowlistedHosts.count))

        for rule in blockRules {
            let action = try XCTUnwrap(rule["action"] as? [String: String])
            let trigger = try XCTUnwrap(rule["trigger"] as? [String: Any])
            XCTAssertEqual(action["type"], "block")
            XCTAssertEqual(
                trigger["if-domain"] as? [String],
                NotionContentBlockingRules.notionDocumentDomains
            )
            XCTAssertEqual(trigger["load-type"] as? [String], ["third-party"])
            XCTAssertNotNil(trigger["url-filter"] as? String)
        }

        let blockedFilters = Set(
            blockRules.compactMap { ($0["trigger"] as? [String: Any])?["url-filter"] as? String }
        )
        for keyHost in ["intercom.io", "segment.io", "amplitude.com", "datadoghq.com", "sentry.io"] {
            XCTAssertTrue(
                blockedFilters.contains(NotionContentBlockingRules.hostURLFilter(for: keyHost)),
                "Expected block rule for \(keyHost)"
            )
        }

        let allowFilters = Set(
            allowRules.compactMap { ($0["trigger"] as? [String: Any])?["url-filter"] as? String }
        )
        for rule in allowRules {
            let action = try XCTUnwrap(rule["action"] as? [String: String])
            XCTAssertEqual(action["type"], "ignore-previous-rules")
        }
        for coreHost in [
            "notion.so",
            "notion.com",
            "notion-static.com",
            "notionusercontent.com",
            "amazonaws.com",
        ] {
            XCTAssertTrue(
                allowFilters.contains(NotionContentBlockingRules.hostURLFilter(for: coreHost)),
                "Expected allowlist rule for \(coreHost)"
            )
        }
    }

    func testHostURLFilterMatchesRootAndSubdomainsWithoutMatchingSuffixSpoofs() throws {
        let pattern = NotionContentBlockingRules.hostURLFilter(for: "segment.io")
        let regex = try NSRegularExpression(pattern: pattern)

        func matches(scheme: String = "https", host: String, path: String) -> Bool {
            let candidate = "\(scheme)://\(host)\(path)"
            let range = NSRange(candidate.startIndex..., in: candidate)
            return regex.firstMatch(in: candidate, range: range) != nil
        }

        XCTAssertTrue(matches(host: "segment.io", path: "/"))
        XCTAssertTrue(matches(host: "segment.io", path: "/v1/t"))
        XCTAssertTrue(matches(host: "api.segment.io", path: "/v1/batch"))
        XCTAssertTrue(matches(scheme: "http", host: "cdn.a.segment.io:443", path: "/analytics.js"))
        XCTAssertFalse(matches(host: "notsegment.io", path: "/v1/t"))
        XCTAssertFalse(matches(host: "segment.io.evil.example", path: "/v1/t"))
        XCTAssertFalse(matches(host: "www.notion.so", path: "/segment.io"))
    }

    func testWebKitCompilesEncodedContentBlockingRules() async throws {
        let store = try XCTUnwrap(WKContentRuleListStore.default())
        let testIdentifier = "com.fantomsuj.Perch.test-content-blocker.\(UUID().uuidString)"
        defer {
            Task { @MainActor in
                try? await store.removeContentRuleList(forIdentifier: testIdentifier)
            }
        }

        let compiled = try await store.compileContentRuleList(
            forIdentifier: testIdentifier,
            encodedContentRuleList: NotionContentBlockingRules.encodedJSON
        )

        let ruleList = try XCTUnwrap(compiled)
        XCTAssertEqual(ruleList.identifier, testIdentifier)

        let controller = WKUserContentController()
        controller.add(ruleList)
    }

    func testControllerCachesCompiledRuleListAcrossLoads() async throws {
        let store = try XCTUnwrap(WKContentRuleListStore.default())
        let testIdentifier = "com.fantomsuj.Perch.test-controller-cache.\(UUID().uuidString)"
        defer {
            Task { @MainActor in
                try? await store.removeContentRuleList(forIdentifier: testIdentifier)
            }
        }

        var loaderCalls = 0
        let blocker = NotionContentBlockerController(
            identifier: testIdentifier,
            encodedRules: NotionContentBlockingRules.encodedJSON,
            loader: { identifier, rules in
                loaderCalls += 1
                guard let compiled = try await store.compileContentRuleList(
                    forIdentifier: identifier,
                    encodedContentRuleList: rules
                ) else {
                    throw NSError(domain: "Test", code: 1)
                }
                return compiled
            }
        )

        let first = await blocker.loadRuleList()
        let second = await blocker.loadRuleList()

        XCTAssertNotNil(first)
        XCTAssertTrue(first === second)
        XCTAssertEqual(loaderCalls, 1)
    }

    func testControllerFailsOpenWhenRuleCompilationThrows() async {
        struct CompilationError: Error {}

        let blocker = NotionContentBlockerController(
            identifier: "com.fantomsuj.Perch.test-fail-open",
            encodedRules: "[]",
            loader: { _, _ in
                throw CompilationError()
            }
        )

        let ruleList = await blocker.loadRuleList()
        XCTAssertNil(ruleList)
    }
}
