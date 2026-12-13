import Foundation
import XCTest
@testable import Perch

final class PageWorkingSetPolicyTests: XCTestCase {
    func testMutationCanonicalizesDeduplicatesOrdersAndSelectsRestorations() throws {
        let policy = PageWorkingSetPolicy(pinLimit: 2, recentLimit: 2)
        let older = try snapshot(id: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA", time: 1)
        let newerDuplicate = try snapshot(id: older.pageID.uppercased(), time: 3)
        let newest = try snapshot(id: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", time: 4)
        let discarded = try snapshot(id: "cccccccccccccccccccccccccccccccc", time: 2)
        let workingSet = PageWorkingSetSnapshot(
            activePage: nil,
            pinnedPages: [older],
            recentPages: [discarded, newerDuplicate],
            restorations: []
        )

        let mutation = policy.recordVisit(newest, in: workingSet)

        XCTAssertEqual(mutation.pinnedPages, [older])
        XCTAssertEqual(mutation.recentPages, [newest, discarded])
        XCTAssertEqual(
            mutation.retainedRestorationIDs,
            Set([older.pageID, newest.pageID, discarded.pageID].map { $0.lowercased() })
        )
    }

    func testPinLimitFailureDoesNotProduceMutation() throws {
        let policy = PageWorkingSetPolicy(pinLimit: 1, recentLimit: 2)
        let pinned = try snapshot(id: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", time: 1)
        let candidate = try snapshot(id: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", time: 2)
        let workingSet = PageWorkingSetSnapshot(
            activePage: nil,
            pinnedPages: [pinned],
            recentPages: [],
            restorations: []
        )

        XCTAssertThrowsError(try policy.setPinned(true, page: candidate, in: workingSet)) {
            XCTAssertEqual($0 as? PageRepositoryError, .pinLimitReached(maximum: 1))
        }
    }

    func testOrderedUniqueKeepsNewestCaseVariantAndUsesStableTieBreak() throws {
        let policy = PageWorkingSetPolicy(pinLimit: 7, recentLimit: 7)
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

    func testSuccessfulPinAndRepinPreserveActivePageAndWorkingSet() throws {
        let policy = PageWorkingSetPolicy(pinLimit: 2, recentLimit: 2)
        let existingPin = try snapshot(id: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", time: 1)
        let candidate = try snapshot(id: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", time: 3)
        let otherRecent = try snapshot(id: "cccccccccccccccccccccccccccccccc", time: 2)
        let active = try snapshot(id: "dddddddddddddddddddddddddddddddd", time: 4)
        let workingSet = PageWorkingSetSnapshot(
            activePage: active,
            pinnedPages: [existingPin],
            recentPages: [candidate, otherRecent],
            restorations: []
        )

        let pinned = try policy.setPinned(true, page: candidate, in: workingSet)
        let repinned = try policy.setPinned(
            true,
            page: candidate,
            in: PageWorkingSetSnapshot(
                activePage: pinned.activePage,
                pinnedPages: pinned.pinnedPages,
                recentPages: pinned.recentPages,
                restorations: []
            )
        )

        XCTAssertEqual(pinned.activePage, active)
        XCTAssertEqual(pinned.pinnedPages, [candidate, existingPin])
        XCTAssertEqual(pinned.recentPages, [otherRecent])
        XCTAssertEqual(repinned, pinned)
    }

    func testUnpinMovesPageToNewestRecentAndUpdatesRestorationRetention() throws {
        let policy = PageWorkingSetPolicy(pinLimit: 2, recentLimit: 2)
        let existingPin = try snapshot(id: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", time: 1)
        let pinned = try snapshot(id: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", time: 3)
        let unpinned = StoredPageSnapshot(
            pageID: pinned.pageID,
            canonicalURL: pinned.canonicalURL,
            displayTitle: pinned.displayTitle,
            timestamp: Date(timeIntervalSince1970: 4)
        )
        let otherRecent = try snapshot(id: "cccccccccccccccccccccccccccccccc", time: 2)
        let workingSet = PageWorkingSetSnapshot(
            activePage: pinned,
            pinnedPages: [pinned, existingPin],
            recentPages: [otherRecent],
            restorations: []
        )

        let mutation = try policy.setPinned(false, page: unpinned, in: workingSet)

        XCTAssertEqual(mutation.activePage, pinned)
        XCTAssertEqual(mutation.pinnedPages, [existingPin])
        XCTAssertEqual(mutation.recentPages, [unpinned, otherRecent])
        XCTAssertEqual(
            mutation.retainedRestorationIDs,
            Set([existingPin.pageID, unpinned.pageID, otherRecent.pageID])
        )
    }

    func testInMemoryMutationDropsOnlyEvictedRestorations() async throws {
        let policy = PageWorkingSetPolicy(pinLimit: 1, recentLimit: 1)
        let evicted = try snapshot(id: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", time: 1)
        let retained = try snapshot(id: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", time: 2)
        let store = InMemoryPageWorkingSetStore(
            snapshot: PageWorkingSetSnapshot(
                activePage: evicted,
                pinnedPages: [],
                recentPages: [evicted],
                restorations: [
                    try restoration(for: evicted),
                    try restoration(for: retained),
                ]
            ),
            policy: policy
        )

        _ = await store.recordVisit(
            try NotionPageReference(validating: retained.canonicalURL)
        )
        let result = await store.workingSet()

        XCTAssertEqual(result.recentPages.map(\.pageID), [retained.pageID])
        XCTAssertEqual(result.restorations.map(\.pageID), [retained.pageID])
    }

    func testInMemoryRecentPiPPagesIncludesPinnedVisitHistory() async throws {
        let pinned = try snapshot(id: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", time: 2)
        let active = try snapshot(id: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", time: 3)
        let store = InMemoryPageWorkingSetStore(
            snapshot: PageWorkingSetSnapshot(
                activePage: active,
                pinnedPages: [pinned],
                recentPages: [active],
                restorations: []
            )
        )

        let recentPages = await store.recentPiPPages(limit: 5)

        XCTAssertEqual(recentPages.pages.map(\.pageID), [active.pageID, pinned.pageID])
    }

    func testHotWebViewPoolSelectsTopPinnedPagesAndFallsBackToRecents() throws {
        let policy = PageWorkingSetPolicy(pinLimit: 7, recentLimit: 7, hotWebViewPoolLimit: 3)
        let pin1 = try snapshot(id: "11111111111111111111111111111111", time: 10)
        let pin2 = try snapshot(id: "22222222222222222222222222222222", time: 20)
        let pin3 = try snapshot(id: "33333333333333333333333333333333", time: 30)
        let pin4 = try snapshot(id: "44444444444444444444444444444444", time: 5)
        let recent1 = try snapshot(id: "55555555555555555555555555555555", time: 40)
        let recent2 = try snapshot(id: "66666666666666666666666666666666", time: 35)

        let fullPins = policy.hotWebViewPoolPages(
            pinnedPages: [pin4, pin1, pin3, pin2],
            recentPages: [recent1, recent2]
        )
        XCTAssertEqual(fullPins.map(\.pageID), [pin3.pageID, pin2.pageID, pin1.pageID])

        let pinsPlusRecent = policy.hotWebViewPoolPages(
            pinnedPages: [pin1],
            recentPages: [recent2, recent1]
        )
        XCTAssertEqual(pinsPlusRecent.map(\.pageID), [pin1.pageID, recent1.pageID, recent2.pageID])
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

    private func restoration(
        for page: StoredPageSnapshot
    ) throws -> DurablePageRestoration {
        try DurablePageRestoration(
            pageID: page.pageID,
            validatingLastURL: page.canonicalURL,
            scrollX: 0,
            scrollY: 0,
            scrollProgress: 0,
            updatedAt: page.timestamp
        )
    }
}
