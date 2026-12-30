protocol PageWorkingSetPersisting: PiPRecentPagesProviding, Sendable {
    func workingSet() async throws -> PageWorkingSetSnapshot
    func recordVisit(_ page: NotionPageReference) async throws -> StoredPageSnapshot
    func saveRestoration(
        _ restoration: DurablePageRestoration
    ) async throws -> DurablePageRestoration
}

extension PageRepository: PageWorkingSetPersisting {}
