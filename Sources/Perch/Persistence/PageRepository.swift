import Foundation
import OSLog
import SwiftData

typealias PageRepositorySaveCheck = @Sendable () throws -> Void

struct StoredPageSnapshot: Equatable, Sendable {
    let pageID: String
    let canonicalURL: URL
    let displayTitle: String?
    let timestamp: Date

    init(
        pageID: String,
        canonicalURL: URL,
        displayTitle: String?,
        timestamp: Date
    ) {
        self.pageID = pageID
        self.canonicalURL = canonicalURL
        self.displayTitle = displayTitle
        self.timestamp = timestamp
    }
}

@ModelActor
actor PageRepository: NotionPageDropTitleProviding {
    private let logger = Logger(
        subsystem: "com.fantomsuj.Perch",
        category: "page-working-set"
    )
    private var clock: any DateProviding = SystemDateProvider()
    private var beforeSave: PageRepositorySaveCheck = {}
    private let policy = PageWorkingSetPolicy.standard

    init(
        container: ModelContainer,
        clock: any DateProviding = SystemDateProvider(),
        beforeSave: @escaping PageRepositorySaveCheck = {}
    ) {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        modelExecutor = DefaultSerialModelExecutor(modelContext: context)
        modelContainer = container
        self.clock = clock
        self.beforeSave = beforeSave
    }

    func workingSet() throws -> PageWorkingSetSnapshot {
        try readWorkingSet().snapshot
    }

    private func readWorkingSet() throws -> (snapshot: PageWorkingSetSnapshot, history: [StoredPageSnapshot]) {
        try bootstrapActivePageIfNeeded()
        let activePage = validActivePage()
        let history = try validRecentPages()
        let recents = policy.recentPages(from: history)
        let workingSetIDs = policy.retainedRestorationIDs(
            activePage: activePage,
            recentPages: recents
        )
        let restorations = try pruneAndReadRestorations(retaining: workingSetIDs)

        let snapshot = PageWorkingSetSnapshot(
            activePage: activePage,
            recentPages: recents,
            restorations: restorations
        )
        return (snapshot, history)
    }

    func recentPiPPages(limit: Int) throws -> PiPRecentPagesSnapshot {
        let (workingSet, history) = try readWorkingSet()
        return PiPRecentPagesSnapshot.assemble(
            activePage: workingSet.activePage,
            recentHistory: history,
            restorations: workingSet.restorations,
            limit: limit,
            policy: policy
        )
    }

    func recordVisit(_ page: NotionPageReference) throws -> StoredPageSnapshot {
        let now = clock.now()
        let pageID = policy.canonicalID(page.pageID)
        let activeModels = try modelContext.fetch(FetchDescriptor<ActivePageModel>())
        let active = activeModels.first(where: { $0.stableID == "active" })
            ?? ActivePageModel(
                pageID: pageID,
                canonicalURL: page.canonicalURL.absoluteString,
                displayTitle: page.displayTitle,
                updatedAt: now
            )
        if active.modelContext == nil {
            modelContext.insert(active)
        }
        for duplicate in activeModels where duplicate !== active {
            modelContext.delete(duplicate)
        }
        active.pageID = pageID
        active.canonicalURL = page.canonicalURL.absoluteString
        active.displayTitle = page.displayTitle
        active.updatedAt = now

        let recent = try commitRecent(page, visitedAt: now)
        return try snapshot(recent)
    }

    func saveRestoration(
        _ restoration: DurablePageRestoration
    ) throws -> DurablePageRestoration {
        let pageID = policy.canonicalID(restoration.pageID)
        let models = try modelContext.fetch(FetchDescriptor<PageRestorationModel>())
        let matching = models.filter { policy.canonicalID($0.stableID) == pageID }
        let model = matching.first
            ?? PageRestorationModel(
                stableID: pageID,
                lastURL: restoration.lastURL.absoluteString,
                scrollX: restoration.scrollX,
                scrollY: restoration.scrollY,
                scrollProgress: restoration.scrollProgress,
                updatedAt: restoration.updatedAt
            )
        if model.modelContext == nil {
            modelContext.insert(model)
        }
        for duplicate in matching.dropFirst() {
            modelContext.delete(duplicate)
        }
        model.stableID = pageID
        model.lastURL = restoration.lastURL.absoluteString
        model.scrollX = restoration.scrollX
        model.scrollY = restoration.scrollY
        model.scrollProgress = restoration.scrollProgress
        model.updatedAt = restoration.updatedAt
        try saveOrRollback()
        return restoration
    }

    func displayTitle(for pageID: String) -> String? {
        let canonicalPageID = policy.canonicalID(pageID)
        guard let history = try? validRecentPages() else { return nil }
        let candidates = [validActivePage()].compactMap { $0 }
            + policy.recentPages(from: history)

        for candidate in candidates where policy.canonicalID(candidate.pageID) == canonicalPageID {
            guard let title = candidate.displayTitle?.trimmingCharacters(
                in: .whitespacesAndNewlines
            ), !title.isEmpty else {
                continue
            }
            return title
        }
        return nil
    }

    /// Stores written before active pages existed only hold favorites, so the
    /// newest one becomes the active page. Nothing else reads favorites.
    private func bootstrapActivePageIfNeeded() throws {
        guard try modelContext.fetch(FetchDescriptor<ActivePageModel>()).isEmpty,
              let legacyPin = policy.orderedUnique(try validPinnedPages()).first
        else {
            return
        }
        modelContext.insert(
            ActivePageModel(
                pageID: legacyPin.pageID,
                canonicalURL: legacyPin.canonicalURL.absoluteString,
                displayTitle: legacyPin.displayTitle,
                updatedAt: legacyPin.timestamp
            )
        )
        try saveOrRollback()
    }

    private func validActivePage() -> StoredPageSnapshot? {
        guard let active = try? modelContext.fetch(FetchDescriptor<ActivePageModel>())
            .sorted(by: { $0.updatedAt > $1.updatedAt })
            .first
        else {
            return nil
        }
        guard let snapshot = snapshotIfValid(active) else {
            logger.error("Skipped page row category=invalid-active-page")
            return nil
        }
        return snapshot
    }

    private func validPinnedPages() throws -> [StoredPageSnapshot] {
        let models = try modelContext.fetch(FetchDescriptor<PinnedPageModel>())
        return models.compactMap { model in
            guard let value = snapshotIfValid(model) else {
                logger.error("Skipped page row category=invalid-pin")
                return nil
            }
            return value
        }
    }

    private func validRecentPages() throws -> [StoredPageSnapshot] {
        let models = try modelContext.fetch(FetchDescriptor<RecentPageModel>())
        return models.compactMap { model in
            guard let value = snapshotIfValid(model) else {
                logger.error("Skipped page row category=invalid-recent")
                return nil
            }
            return value
        }
    }

    private func commitRecent(
        _ page: NotionPageReference,
        visitedAt: Date
    ) throws -> RecentPageModel {
        // The active row may already be staged when a fetch fails.
        var committed = false
        defer {
            if !committed { modelContext.rollback() }
        }
        let pageID = policy.canonicalID(page.pageID)
        let models = try modelContext.fetch(FetchDescriptor<RecentPageModel>())
        let matching = models.filter { policy.canonicalID($0.stableID) == pageID }
        let model = matching.first
            ?? RecentPageModel(
                stableID: pageID,
                canonicalURL: page.canonicalURL.absoluteString,
                displayTitle: page.displayTitle,
                visitedAt: visitedAt
            )
        // Replace all aliases with the upserted row before deleting duplicates.
        let history = models.filter { policy.canonicalID($0.stableID) != pageID } + [model]
        if model.modelContext == nil {
            modelContext.insert(model)
        }
        for duplicate in matching.dropFirst() {
            modelContext.delete(duplicate)
        }
        model.stableID = pageID
        model.canonicalURL = page.canonicalURL.absoluteString
        model.displayTitle = page.displayTitle
        model.visitedAt = visitedAt
        try pruneHistory(history)
        try beforeSave()
        try modelContext.save()
        committed = true
        return model
    }

    private func pruneHistory(_ models: [RecentPageModel]) throws {
        let sorted = models.sorted {
            if $0.visitedAt != $1.visitedAt { return $0.visitedAt > $1.visitedAt }
            return policy.canonicalID($0.stableID) < policy.canonicalID($1.stableID)
        }
        for model in sorted.dropFirst(policy.recentLimit) {
            modelContext.delete(model)
        }
        let retained = sorted.prefix(policy.recentLimit).compactMap { snapshotIfValid($0) }
        _ = try pruneAndReadRestorations(
            retaining: policy.retainedRestorationIDs(activePage: nil, recentPages: retained),
            saveChanges: false
        )
    }

    private func pruneAndReadRestorations(
        retaining pageIDs: Set<String>,
        saveChanges: Bool = true
    ) throws -> [DurablePageRestoration] {
        let models = try modelContext.fetch(FetchDescriptor<PageRestorationModel>())
        var values: [DurablePageRestoration] = []
        var changed = false
        for model in models {
            let pageID = policy.canonicalID(model.stableID)
            guard pageIDs.contains(pageID) else {
                modelContext.delete(model)
                changed = true
                continue
            }
            guard let value = restorationIfValid(model) else {
                logger.error("Skipped page row category=invalid-restoration")
                modelContext.delete(model)
                changed = true
                continue
            }
            values.append(value)
        }
        if changed && saveChanges {
            try saveOrRollback()
        }
        return values.sorted {
            if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
            return policy.canonicalID($0.pageID) < policy.canonicalID($1.pageID)
        }
    }

    private func restorationIfValid(
        _ model: PageRestorationModel
    ) -> DurablePageRestoration? {
        guard let url = URL(string: model.lastURL) else { return nil }
        return try? DurablePageRestoration(
            pageID: model.stableID,
            validatingLastURL: url,
            scrollX: model.scrollX,
            scrollY: model.scrollY,
            scrollProgress: model.scrollProgress,
            updatedAt: model.updatedAt
        )
    }

    private func snapshot(_ model: RecentPageModel) throws -> StoredPageSnapshot {
        guard let value = snapshotIfValid(model) else {
            throw PageRepositoryError.invalidStoredValue(model.canonicalURL)
        }
        return value
    }

    private func snapshotIfValid(_ model: PinnedPageModel) -> StoredPageSnapshot? {
        validatedSnapshot(
            stableID: model.stableID,
            canonicalURL: model.canonicalURL,
            displayTitle: model.displayTitle,
            timestamp: model.pinnedAt
        )
    }

    private func snapshotIfValid(_ model: RecentPageModel) -> StoredPageSnapshot? {
        validatedSnapshot(
            stableID: model.stableID,
            canonicalURL: model.canonicalURL,
            displayTitle: model.displayTitle,
            timestamp: model.visitedAt
        )
    }

    private func snapshotIfValid(_ model: ActivePageModel) -> StoredPageSnapshot? {
        validatedSnapshot(
            stableID: model.pageID,
            canonicalURL: model.canonicalURL,
            displayTitle: model.displayTitle,
            timestamp: model.updatedAt
        )
    }

    private func validatedSnapshot(
        stableID: String,
        canonicalURL: String,
        displayTitle: String?,
        timestamp: Date
    ) -> StoredPageSnapshot? {
        guard let url = URL(string: canonicalURL),
              let page = try? NotionPageReference(validating: url),
              policy.canonicalID(page.pageID) == policy.canonicalID(stableID)
        else {
            return nil
        }
        return StoredPageSnapshot(
            pageID: page.pageID,
            canonicalURL: page.canonicalURL,
            displayTitle: displayTitle,
            timestamp: timestamp
        )
    }

    private func saveOrRollback() throws {
        do {
            try beforeSave()
            try modelContext.save()
        } catch {
            modelContext.rollback()
            throw error
        }
    }
}
