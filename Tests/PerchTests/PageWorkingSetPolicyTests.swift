import Foundation
import XCTest
@testable import Perch

final class PageWorkingSetPolicyTests: XCTestCase {
    func testOrderedUniqueKeepsNewestCaseVariantAndUsesStableTieBreak() throws {
        let policy = PageWorkingSetPolicy(recentLimit: 7)
        let older = try snapshot(id: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", time: 1)
        let newerDuplicate = StoredPageSnapshot(
            pageID: older.pageID.uppercased(),
            canonicalURL: older.canonicalURL,
            displayTitle: "Newest duplicate",
            timestamp: Date(timeIntervalSince1970: 3)
        )
        let tieLow = try snapshot(id: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", time: 2)
        let tieHigh = try snapshot(id: "cccccccccccccccccccccccccccccccc", time: 2)

        let result = policy.orderedUnique([older, tieHigh, newerDuplicate, tieLow])

        XCTAssertEqual(
            result.map { $0.pageID.lowercased() },
            [newerDuplicate.pageID, tieLow.pageID, tieHigh.pageID].map { $0.lowercased() }
        )
        XCTAssertEqual(result.first?.displayTitle, "Newest duplicate")
    }

    func testRecentPagesKeepsNewestUniquePagesUpToTheLimit() throws {
        let policy = PageWorkingSetPolicy(recentLimit: 2)
        let oldest = try snapshot(id: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", time: 1)
        let middle = try snapshot(id: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", time: 2)
        let newest = try snapshot(id: "cccccccccccccccccccccccccccccccc", time: 3)

        XCTAssertEqual(policy.recentPages(from: [oldest, newest, middle, newest]), [newest, middle])
    }

    func testRetainedRestorationsIncludeAnActivePageWithoutARecentRow() throws {
        let active = try snapshot(id: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", time: 1)
        let recent = try snapshot(id: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", time: 2)

        XCTAssertEqual(
            PageWorkingSetPolicy.standard.retainedRestorationIDs(
                activePage: active,
                recentPages: [recent]
            ),
            [active.pageID, recent.pageID]
        )
    }

    func testHotWebViewPoolSelectsNewestRecentPages() throws {
        let policy = PageWorkingSetPolicy(recentLimit: 7, hotWebViewPoolLimit: 2)
        let oldest = try snapshot(id: "11111111111111111111111111111111", time: 10)
        let middle = try snapshot(id: "22222222222222222222222222222222", time: 20)
        let newest = try snapshot(id: "33333333333333333333333333333333", time: 30)

        XCTAssertEqual(
            policy.hotWebViewPoolIDs(recentPages: [oldest, newest, middle]),
            [newest.pageID, middle.pageID]
        )
    }

    func testNextEvictableHotWebViewIDPrefersLeastRecentlyUsedNonActiveSlot() {
        let policy = PageWorkingSetPolicy.standard

        XCTAssertEqual(
            policy.nextEvictableHotWebViewID(
                from: ["aaaa", "bbbb", "cccc"],
                activePageID: "AAAA"
            ),
            "bbbb"
        )
        XCTAssertEqual(
            policy.nextEvictableHotWebViewID(
                from: ["aaaa", "bbbb"],
                activePageID: "bbbb"
            ),
            "aaaa"
        )
        XCTAssertNil(
            policy.nextEvictableHotWebViewID(
                from: ["aaaa"],
                activePageID: "aaaa"
            )
        )
    }

    private func snapshot(id: String, time: TimeInterval) throws -> StoredPageSnapshot {
        let page = try NotionPageReference(
            validating: XCTUnwrap(URL(string: "https://www.notion.so/Page-\(id)"))
        )
        return StoredPageSnapshot(
            pageID: page.pageID,
            canonicalURL: page.canonicalURL,
            displayTitle: nil,
            timestamp: Date(timeIntervalSince1970: time)
        )
    }
}
