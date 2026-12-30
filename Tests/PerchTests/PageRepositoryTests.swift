import Foundation
import SwiftData
import XCTest
@testable import Perch

final class PageRepositoryTests: XCTestCase {
    func testDisplayTitleUsesCanonicalIDAndPrefersActiveThenRecent() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let active = try page(slug: "Active", id: firstPageID)
        let recent = try page(slug: "Recent", id: "11111111111111111111111111111111")
        let blank = try page(slug: "Blank", id: "22222222222222222222222222222222")

        context.insert(
            ActivePageModel(
                pageID: active.pageID.uppercased(),
                canonicalURL: active.canonicalURL.absoluteString,
                displayTitle: "Active title",
                updatedAt: Date(timeIntervalSince1970: 4)
            )
        )
        context.insert(
            RecentPageModel(
                stableID: active.pageID,
                canonicalURL: active.canonicalURL.absoluteString,
                displayTitle: "Recent title",
                visitedAt: Date(timeIntervalSince1970: 2)
            )
        )
        context.insert(
            RecentPageModel(
                stableID: recent.pageID.uppercased(),
                canonicalURL: recent.canonicalURL.absoluteString,
                displayTitle: "Recent only",
                visitedAt: Date(timeIntervalSince1970: 1)
            )
        )
        context.insert(
            RecentPageModel(
                stableID: blank.pageID,
                canonicalURL: blank.canonicalURL.absoluteString,
                displayTitle: " \n ",
                visitedAt: Date(timeIntervalSince1970: 1)
            )
        )
        try context.save()

        let repository = PageRepository(container: container)
        let activeTitle = await repository.displayTitle(for: active.pageID.uppercased())
        let recentTitle = await repository.displayTitle(for: recent.pageID)
        let blankTitle = await repository.displayTitle(for: blank.pageID)
        let unknownTitle = await repository.displayTitle(for: "unknown")

        XCTAssertEqual(activeTitle, "Active title")
        XCTAssertEqual(recentTitle, "Recent only")
        XCTAssertNil(blankTitle)
        XCTAssertNil(unknownTitle)
    }

    func testDisplayTitleSkipsBlankSnapshotsBeforeContinuingPrecedence() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let page = try self.page(slug: "Project", id: firstPageID)
        context.insert(
            ActivePageModel(
                pageID: page.pageID,
                canonicalURL: page.canonicalURL.absoluteString,
                displayTitle: " \n ",
                updatedAt: Date(timeIntervalSince1970: 3)
            )
        )
        context.insert(
            RecentPageModel(
                stableID: page.pageID,
                canonicalURL: page.canonicalURL.absoluteString,
                displayTitle: "Recent title",
                visitedAt: Date(timeIntervalSince1970: 1)
            )
        )
        try context.save()

        let title = await PageRepository(container: container).displayTitle(for: page.pageID)

        XCTAssertEqual(title, "Recent title")
    }

    func testRecentPiPPagesHonorsLimitAndRetainsMatchingRestorations() async throws {
        let clock = TestDateProvider(Date(timeIntervalSince1970: 1_000))
        let repository = PageRepository(container: try makeContainer(), clock: clock)
        let older = try page(slug: "Older", id: firstPageID)
        let newer = try page(slug: "Newer", id: secondPageID)
        _ = try await repository.recordVisit(older)
        let restoration = try DurablePageRestoration(
            pageID: older.pageID,
            validatingLastURL: older.canonicalURL,
            scrollX: 4,
            scrollY: 80,
            scrollProgress: 0.25,
            updatedAt: clock.now()
        )
        _ = try await repository.saveRestoration(restoration)
        clock.advance(by: 100)
        _ = try await repository.recordVisit(newer)

        let limited = try await repository.recentPiPPages(limit: 1)
        let complete = try await repository.recentPiPPages(limit: 5)

        XCTAssertEqual(limited.pages.map(\.pageID), [newer.pageID])
        XCTAssertEqual(complete.pages.map(\.pageID), [newer.pageID, older.pageID])
        XCTAssertEqual(complete.restoration(for: older.pageID), restoration)
        XCTAssertNil(complete.restoration(for: newer.pageID))
        let workingSet = try await repository.workingSet()
        XCTAssertEqual(workingSet.restorations, [restoration])
    }

    func testRecentPiPPagesDeduplicatesCaseInsensitivelyAndKeepsActiveFallback() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let active = try page(slug: "Active", id: firstPageID)
        context.insert(
            ActivePageModel(
                pageID: active.pageID.uppercased(),
                canonicalURL: active.canonicalURL.absoluteString,
                displayTitle: active.displayTitle,
                updatedAt: Date(timeIntervalSince1970: 2_000)
            )
        )
        context.insert(
            RecentPageModel(
                stableID: active.pageID,
                canonicalURL: active.canonicalURL.absoluteString,
                displayTitle: active.displayTitle,
                visitedAt: Date(timeIntervalSince1970: 1_000)
            )
        )
        try context.save()

        let repository = PageRepository(container: container)
        let result = try await repository.recentPiPPages(limit: -1)
        let fallback = try await repository.recentPiPPages(limit: 5)

        XCTAssertTrue(result.pages.isEmpty)
        XCTAssertEqual(fallback.pages.map(\.pageID), [active.pageID])
        XCTAssertEqual(fallback.activePageID, active.pageID)
    }

    func testRecordVisitUpdatesActivePageAndKeepsOnlySevenRecents() async throws {
        let repository = try PageRepository(container: makeContainer())
        let pages = try (0..<8).map(page(number:))

        for page in pages {
            _ = try await repository.recordVisit(page)
        }

        let workingSet = try await repository.workingSet()
        XCTAssertEqual(workingSet.activePage?.pageID, pages[7].pageID)
        XCTAssertEqual(
            workingSet.recentPages.map(\.pageID),
            pages[1...7].reversed().map(\.pageID)
        )
    }

    func testVisitAndRestorationPruningCommitTogether() async throws {
        let saves = FailNextPageSave()
        let repository = try PageRepository(container: makeContainer(), beforeSave: saves.check)
        let outgoing = try page(number: 0)
        let incoming = try page(number: 1)
        _ = try await repository.saveRestoration(
            try DurablePageRestoration(
                pageID: outgoing.pageID,
                validatingLastURL: outgoing.canonicalURL,
                scrollX: 0,
                scrollY: 50,
                scrollProgress: 0.5,
                updatedAt: Date()
            )
        )
        let before = saves.count
        _ = try await repository.recordVisit(incoming)
        XCTAssertEqual(saves.count, before + 1)
        let result = try await repository.workingSet()
        XCTAssertEqual(result.activePage?.pageID, incoming.pageID)
        XCTAssertTrue(result.restorations.isEmpty)
        XCTAssertEqual(saves.count, before + 1)
    }

    func testRestorationOutsideWorkingSetIsPruned() async throws {
        let repository = try PageRepository(container: makeContainer())
        let retained = try page(number: 0)
        let pruned = try page(number: 1)
        _ = try await repository.recordVisit(retained)
        _ = try await repository.saveRestoration(
            try DurablePageRestoration(
                pageID: retained.pageID,
                validatingLastURL: retained.canonicalURL,
                scrollX: 4,
                scrollY: 80,
                scrollProgress: 0.25,
                updatedAt: Date(timeIntervalSince1970: 2_000)
            )
        )
        _ = try await repository.saveRestoration(
            try DurablePageRestoration(
                pageID: pruned.pageID,
                validatingLastURL: pruned.canonicalURL,
                scrollX: 0,
                scrollY: 10,
                scrollProgress: 0.1,
                updatedAt: Date(timeIntervalSince1970: 2_001)
            )
        )

        let workingSet = try await repository.workingSet()
        XCTAssertEqual(workingSet.restorations.map(\.pageID), [retained.pageID])
        XCTAssertEqual(workingSet.restorations.first?.scrollY, 80)
    }

    func testWorkingSetSkipsCorruptRowsWithoutDiscardingValidRows() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let valid = try page(number: 0)
        context.insert(
            RecentPageModel(
                stableID: valid.pageID,
                canonicalURL: valid.canonicalURL.absoluteString,
                displayTitle: valid.displayTitle,
                visitedAt: Date(timeIntervalSince1970: 4_000)
            )
        )
        context.insert(
            RecentPageModel(
                stableID: secondPageID,
                canonicalURL: "https://example.com/not-notion",
                displayTitle: "Corrupt",
                visitedAt: Date(timeIntervalSince1970: 5_000)
            )
        )
        try context.save()

        let workingSet = try await PageRepository(container: container).workingSet()
        XCTAssertEqual(workingSet.recentPages.map(\.pageID), [valid.pageID])
    }

    func testBootstrapActivePageUsesNewestLegacyPin() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let older = try page(number: 1)
        let newer = try page(number: 0)
        context.insert(
            PinnedPageModel(
                stableID: newer.pageID,
                canonicalURL: newer.canonicalURL.absoluteString,
                displayTitle: "Newer",
                pinnedAt: Date(timeIntervalSince1970: 2_000)
            )
        )
        context.insert(
            PinnedPageModel(
                stableID: older.pageID,
                canonicalURL: older.canonicalURL.absoluteString,
                displayTitle: "Older",
                pinnedAt: Date(timeIntervalSince1970: 1_000)
            )
        )
        try context.save()

        let repository = PageRepository(container: container)
        let workingSet = try await repository.workingSet()

        XCTAssertEqual(workingSet.activePage?.pageID, newer.pageID)
    }

    func testLeftoverFavoritesDoNotAffectTheWorkingSet() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let favorites = try (0..<3).map(page(number:))
        for favorite in favorites {
            context.insert(
                PinnedPageModel(
                    stableID: favorite.pageID,
                    canonicalURL: favorite.canonicalURL.absoluteString,
                    displayTitle: favorite.displayTitle,
                    role: "Today",
                    pinnedAt: Date(timeIntervalSince1970: 9_000)
                )
            )
        }
        try context.save()
        let repository = PageRepository(container: container)
        let visited = try page(number: 5)

        _ = try await repository.recordVisit(visited)
        _ = try await repository.recordVisit(favorites[0])
        let workingSet = try await repository.workingSet()

        XCTAssertEqual(
            workingSet.recentPages.map(\.pageID),
            [favorites[0].pageID, visited.pageID]
        )
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<PinnedPageModel>()), 3)
    }

    func testUpgradedActivePageKeepsItsRestorationWithoutARecentRow() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let favorite = try page(number: 0)
        context.insert(
            PinnedPageModel(
                stableID: favorite.pageID,
                canonicalURL: favorite.canonicalURL.absoluteString,
                displayTitle: favorite.displayTitle,
                pinnedAt: Date(timeIntervalSince1970: 1_000)
            )
        )
        context.insert(
            PageRestorationModel(
                stableID: favorite.pageID,
                lastURL: favorite.canonicalURL.absoluteString,
                scrollX: 0,
                scrollY: 80,
                scrollProgress: 0.5,
                updatedAt: Date(timeIntervalSince1970: 1_000)
            )
        )
        try context.save()

        let workingSet = try await PageRepository(container: container).workingSet()

        XCTAssertEqual(workingSet.activePage?.pageID, favorite.pageID)
        XCTAssertTrue(workingSet.recentPages.isEmpty)
        XCTAssertEqual(workingSet.restorations.map(\.pageID), [favorite.pageID])
    }

    func testFailedVisitIsRolledBackBeforeLaterVisit() async throws {
        let failure = FailNextPageSave()
        let repository = try PageRepository(
            container: makeContainer(),
            clock: TestDateProvider(Date(timeIntervalSince1970: 4_000)),
            beforeSave: failure.check
        )

        failure.failNext()
        do {
            _ = try await repository.recordVisit(try page(slug: "Failed-Visit", id: firstPageID))
            XCTFail("Expected injected visit save failure")
        } catch is FailNextPageSave.ExpectedFailure {}

        _ = try await repository.recordVisit(try page(slug: "Saved", id: secondPageID))
        let workingSet = try await repository.workingSet()
        XCTAssertEqual(workingSet.activePage?.pageID, secondPageID)
        XCTAssertEqual(workingSet.recentPages.map(\.pageID), [secondPageID])
    }

    private func makeContainer() throws -> ModelContainer {
        try PerchPersistence.makeContainer(inMemory: true)
    }

    private func page(slug: String, id: String) throws -> NotionPageReference {
        try NotionPageReference(validating: XCTUnwrap(URL(string: "https://www.notion.so/\(slug)-\(id)")))
    }

    private func page(number: Int) throws -> NotionPageReference {
        let id = String(format: "%032x", number + 1)
        return try page(slug: "Page-\(number)", id: id)
    }

    private var firstPageID: String { "0123456789abcdef0123456789abcdef" }
    private var secondPageID: String { "fedcba9876543210fedcba9876543210" }
}

private final class AdvancingPageClock: DateProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(start: Date) {
        current = start
    }

    func now() -> Date {
        lock.withLock {
            defer { current = current.addingTimeInterval(1) }
            return current
        }
    }
}

private final class FailNextPageSave: @unchecked Sendable {
    struct ExpectedFailure: Error {}

    private let lock = NSLock()
    private var shouldFail = false
    private var attempts = 0
    var count: Int { lock.withLock { attempts } }

    func failNext() {
        lock.withLock { shouldFail = true }
    }

    func check() throws {
        try lock.withLock {
            attempts += 1
            if shouldFail {
                shouldFail = false
                throw ExpectedFailure()
            }
        }
    }
}
