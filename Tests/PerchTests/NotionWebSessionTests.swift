import AppKit
import Combine
@testable import Perch
import WebKit
import XCTest

@MainActor
final class NotionWebSessionTests: XCTestCase {
    private let firstPageID = "0123456789abcdef0123456789abcdef"
    private let secondPageID = "fedcba9876543210fedcba9876543210"

    func testSessionStartsUnloadedWithoutCreatingWebView() {
        let session = NotionWebSession()

        XCTAssertNil(session.webView)
        XCTAssertEqual(session.state, .unloaded)
    }

    func testCustomPinnedURLLoadsInThePanelAndSkipsNotionPageAdoption() throws {
        var loadedURLs: [URL] = []
        let session = NotionWebSession(loadRequest: { _, request in
            if let url = request.url {
                loadedURLs.append(url)
            }
        })
        let pin = try CustomPinnedURL(validatingString: "https://canvas.example.edu/courses/12")
        let notionURL = try XCTUnwrap(
            URL(string: "https://www.notion.so/Notes-\(firstPageID)")
        )

        session.activate(customURL: pin)

        XCTAssertEqual(session.activeCustomURL, pin)
        XCTAssertNil(session.activePage)
        XCTAssertEqual(session.browsingMode, .customPinned)
        XCTAssertFalse(session.isAgentStreamTargetAvailable)
        XCTAssertNil(session.agentStreamOpaquePageID)
        XCTAssertEqual(loadedURLs, [pin.canonicalURL])
        XCTAssertEqual(
            session.navigationPolicy(
                for: pin.canonicalURL,
                context: .mainFrame
            ),
            .allow
        )
        XCTAssertEqual(
            session.navigationPolicy(
                for: try XCTUnwrap(URL(string: "https://sso.example.edu/cas")),
                context: .mainFrame
            ),
            .allow
        )

        var resolvedPages: [NotionPageReference] = []
        session.onPageResolved = { resolvedPages.append($0) }
        let webView = try XCTUnwrap(session.webView)
        session.adoptResolvedPage(at: notionURL, from: webView)

        XCTAssertTrue(resolvedPages.isEmpty)
        XCTAssertEqual(session.activeCustomURL, pin)
        XCTAssertNil(session.activePage)
    }


    func testInteractionStateCacheCapsEntriesAndRefreshesUpdatedKeys() {
        var cache = NotionInteractionStateCache(capacity: 2)
        cache.insert("first-state", forKey: "first")
        cache.insert("second-state", forKey: "second")
        cache.insert("first-newer-state", forKey: "first")
        cache.insert("third-state", forKey: "third")

        XCTAssertNil(cache.takeValue(forKey: "second"))
        XCTAssertEqual(cache.takeValue(forKey: "first") as? String, "first-newer-state")
        XCTAssertEqual(cache.takeValue(forKey: "third") as? String, "third-state")
        XCTAssertEqual(cache.count, 0)
    }

    func testSessionMeasuresRestorationAndWebViewEvictionWithCacheCount() throws {
        let signposter = PerformanceSignposterSpy()
        let documentID = UUID()
        let session = NotionWebSession(
            loadRequest: { _, _ in },
            interactionStateReader: { _ in "saved" },
            usefulContentDocumentIdentifierReader: { _, completion in
                completion(documentID)
            },
            performanceSignposter: signposter
        )
        let page = try makePage(id: firstPageID, title: "Roadmap")
        session.activate(page: page)
        let webView = try XCTUnwrap(session.webView)

        session.webView(webView, didCommit: nil)
        session.webView(webView, didFinish: nil)
        session.handleUsefulContent(
            NotionUsefulContentMessage(state: .ready, documentID: documentID),
            from: webView,
            generation: 1
        )
        session.panelDidHide()
        session.handleMemoryPressure(.critical)

        XCTAssertTrue(signposter.beginCalls.contains(.notionSessionRestoration))
        XCTAssertTrue(signposter.beginCalls.contains(.webViewConstruction))
        XCTAssertTrue(signposter.beginCalls.contains(.navigationRequestToCommit))
        XCTAssertTrue(signposter.beginCalls.contains(.commitToUsefulContent))
        XCTAssertEqual(signposter.endCalls.filter { $0.outcome == .failure }.count, 0)
        XCTAssertEqual(signposter.endCalls.last?.metadata.cacheEntryCount, 1)
    }

    func testWarmShortcutPresentationEndsAfterRetainedContentIsAttached() throws {
        let signposter = PerformanceSignposterSpy()
        var attachmentActions: [@MainActor () -> Void] = []
        let session = NotionWebSession(
            loadRequest: { _, _ in },
            scheduleAfterAttachment: { attachmentActions.append($0) },
            performanceSignposter: signposter
        )
        let page = try makePage(id: firstPageID, title: "Roadmap")
        session.activate(page: page)
        let webView = try XCTUnwrap(session.webView)
        session.webView(webView, didFinish: nil)
        session.panelDidHide()
        let token = signposter.begin(.shortcutPressToUsefulContent)
        session.beginShortcutPresentationMeasurement(
            signposter: signposter,
            token: token,
            retention: .warm
        )

        session.panelDidShow()

        XCTAssertNil(signposter.endCalls.first { $0.token == token })
        attachmentActions.forEach { $0() }

        let shortcutEnd = try XCTUnwrap(
            signposter.endCalls.first { $0.token == token }
        )
        XCTAssertEqual(shortcutEnd.outcome, .success)
        XCTAssertEqual(shortcutEnd.metadata.webViewRetention, .warm)
    }

    func testStaleAttachmentCannotFocusOrFinishTheNextWarmPresentation() throws {
        let signposter = PerformanceSignposterSpy()
        var attachmentActions: [@MainActor () -> Void] = []
        var focusCount = 0
        let session = NotionWebSession(
            loadRequest: { _, _ in },
            scheduleAfterAttachment: { attachmentActions.append($0) },
            focusWebView: { _ in focusCount += 1 },
            performanceSignposter: signposter
        )
        try session.activate(page: makePage(id: firstPageID, title: "Roadmap"))
        let webView = try XCTUnwrap(session.webView)
        session.webView(webView, didFinish: nil)

        func showViaShortcut() throws -> PerformanceIntervalToken {
            session.panelDidHide()
            let token = try XCTUnwrap(signposter.begin(.shortcutPressToUsefulContent))
            session.beginShortcutPresentationMeasurement(
                signposter: signposter, token: token, retention: .warm
            )
            session.panelDidShow()
            return token
        }

        let firstShortcut = try showViaShortcut()
        let firstResume = try XCTUnwrap(
            signposter.beginRecords.last { $0.operation == .hiddenPanelWarmResume }?.token
        )
        let staleActions = attachmentActions
        attachmentActions.removeAll()
        let secondShortcut = try showViaShortcut()

        staleActions.forEach { $0() }
        XCTAssertEqual(focusCount, 0)
        XCTAssertEqual(signposter.endCalls.first { $0.token == firstShortcut }?.outcome, .cancelled)
        XCTAssertEqual(signposter.endCalls.first { $0.token == firstResume }?.outcome, .cancelled)
        XCTAssertNil(signposter.endCalls.first { $0.token == secondShortcut })

        attachmentActions.forEach { $0() }
        XCTAssertEqual(focusCount, 1)
        XCTAssertEqual(signposter.endCalls.first { $0.token == secondShortcut }?.outcome, .success)
    }

    func testEvictedShortcutPresentationWaitsForNavigationReadiness() throws {
        let signposter = PerformanceSignposterSpy()
        let documentID = UUID()
        let session = NotionWebSession(
            loadRequest: { _, _ in },
            interactionStateReader: { _ in "saved" },
            usefulContentDocumentIdentifierReader: { _, completion in
                completion(documentID)
            },
            performanceSignposter: signposter
        )
        let page = try makePage(id: firstPageID, title: "Roadmap")
        session.activate(page: page)
        try session.webView(XCTUnwrap(session.webView), didFinish: nil)
        session.panelDidHide()
        session.handleMemoryPressure(.critical)
        XCTAssertEqual(session.webViewRetention, .evicted)
        let token = signposter.begin(.shortcutPressToUsefulContent)
        session.beginShortcutPresentationMeasurement(
            signposter: signposter,
            token: token,
            retention: .evicted
        )
        session.panelDidShow()

        XCTAssertNil(signposter.endCalls.first { $0.token == token })
        let restoredWebView = try XCTUnwrap(session.webView)
        session.webView(restoredWebView, didFinish: nil)
        XCTAssertNil(signposter.endCalls.first { $0.token == token })
        session.handleUsefulContent(
            NotionUsefulContentMessage(state: .ready, documentID: documentID),
            from: restoredWebView,
            generation: 3
        )
        let shortcutEnd = try XCTUnwrap(
            signposter.endCalls.first { $0.token == token }
        )
        XCTAssertEqual(shortcutEnd.outcome, .success)
        XCTAssertEqual(shortcutEnd.metadata.webViewRetention, .evicted)
    }

    func testInteractionStateRestorationMeasuresThroughUsefulContent() throws {
        let signposter = PerformanceSignposterSpy()
        let documentID = UUID()
        let first = try makePage(id: firstPageID, title: "First")
        let second = try makePage(id: secondPageID, title: "Second")
        let session = NotionWebSession(
            loadRequest: { _, _ in },
            webViewFactory: { TrustedURLWebView(url: first.canonicalURL) },
            interactionStateReader: { _ in "saved-state" },
            interactionStateWriter: { _, _ in },
            usefulContentDocumentIdentifierReader: { _, completion in
                completion(documentID)
            },
            performanceSignposter: signposter
        )

        session.activate(page: first)
        session.activate(page: second)
        session.activate(page: first)
        let restoredWebView = try XCTUnwrap(session.webView)
        let token = try XCTUnwrap(
            signposter.beginRecords.last {
                $0.operation == .interactionStateRestoreToUsefulContent
            }?.token
        )

        session.handleUsefulContent(
            NotionUsefulContentMessage(state: .ready, documentID: documentID),
            from: restoredWebView,
            generation: 1
        )

        XCTAssertEqual(
            signposter.endCalls.first { $0.token == token }?.outcome,
            .success
        )
    }

    func testRendererRecoveryMeasuresThroughUsefulContent() throws {
        let signposter = PerformanceSignposterSpy()
        let documentID = UUID()
        let session = NotionWebSession(
            loadRequest: { _, _ in },
            usefulContentDocumentIdentifierReader: { _, completion in
                completion(documentID)
            },
            performanceSignposter: signposter
        )
        let page = try makePage(id: firstPageID, title: "Roadmap")
        session.activate(page: page)
        let webView = try XCTUnwrap(session.webView)

        session.webViewWebContentProcessDidTerminate(webView)
        let token = try XCTUnwrap(
            signposter.beginRecords.last {
                $0.operation == .rendererRecoveryToUsefulContent
            }?.token
        )
        session.webView(webView, didCommit: nil)
        session.handleUsefulContent(
            NotionUsefulContentMessage(state: .ready, documentID: documentID),
            from: webView,
            generation: 3
        )

        XCTAssertEqual(
            signposter.endCalls.first { $0.token == token }?.outcome,
            .success
        )
    }

    func testHiddenWarmResumeEndsAfterAttachmentWorkRuns() throws {
        let signposter = PerformanceSignposterSpy()
        var attachmentActions: [@MainActor () -> Void] = []
        let session = NotionWebSession(
            loadRequest: { _, _ in },
            scheduleAfterAttachment: { attachmentActions.append($0) },
            performanceSignposter: signposter
        )
        try session.activate(page: makePage(id: firstPageID, title: "Roadmap"))
        let webView = try XCTUnwrap(session.webView)
        session.webView(webView, didFinish: nil)
        session.panelDidHide()

        session.panelDidShow()
        let token = try XCTUnwrap(
            signposter.beginRecords.last { $0.operation == .hiddenPanelWarmResume }?.token
        )
        XCTAssertNil(signposter.endCalls.first { $0.token == token })
        attachmentActions.forEach { $0() }

        XCTAssertEqual(
            signposter.endCalls.first { $0.token == token }?.outcome,
            .success
        )
    }

    func testShowingDifferentHiddenPageDoesNotMeasureWarmResume() throws {
        let signposter = PerformanceSignposterSpy()
        let session = NotionWebSession(
            loadRequest: { _, _ in },
            performanceSignposter: signposter
        )
        try session.activate(page: makePage(id: firstPageID, title: "First"))
        session.panelDidHide()
        try session.activate(page: makePage(id: secondPageID, title: "Second"))

        session.panelDidShow()

        XCTAssertFalse(signposter.beginCalls.contains(.hiddenPanelWarmResume))
    }

    func testUsefulContentTimeoutFailsCurrentMeasurementsExactlyOnce() throws {
        let signposter = PerformanceSignposterSpy()
        let documentID = UUID()
        let session = NotionWebSession(
            loadRequest: { _, _ in },
            usefulContentDocumentIdentifierReader: { _, completion in
                completion(documentID)
            },
            performanceSignposter: signposter
        )
        try session.activate(page: makePage(id: firstPageID, title: "Roadmap"))
        let webView = try XCTUnwrap(session.webView)
        session.webView(webView, didCommit: nil)
        let token = try XCTUnwrap(
            signposter.beginRecords.last { $0.operation == .commitToUsefulContent }?.token
        )

        let message = NotionUsefulContentMessage(
            state: .timedOut,
            documentID: documentID
        )
        session.handleUsefulContent(message, from: webView, generation: 1)
        session.handleUsefulContent(message, from: webView, generation: 1)

        let ends = signposter.endCalls.filter { $0.token == token }
        XCTAssertEqual(ends.count, 1)
        XCTAssertEqual(ends.first?.outcome, .failure)
    }

    func testStaleDocumentReadinessCannotEndReplacementNavigationMeasurement() throws {
        let signposter = PerformanceSignposterSpy()
        let staleDocumentID = UUID()
        var currentDocumentID = staleDocumentID
        let session = NotionWebSession(
            loadRequest: { _, _ in },
            usefulContentDocumentIdentifierReader: { _, completion in
                completion(currentDocumentID)
            },
            performanceSignposter: signposter
        )
        try session.activate(page: makePage(id: firstPageID, title: "Roadmap"))
        let webView = try XCTUnwrap(session.webView)
        session.webView(webView, didCommit: nil)

        session.reload()
        currentDocumentID = UUID()
        session.webView(webView, didCommit: nil)
        let replacementToken = try XCTUnwrap(
            signposter.beginRecords.last { $0.operation == .commitToUsefulContent }?.token
        )

        session.handleUsefulContent(
            NotionUsefulContentMessage(state: .ready, documentID: staleDocumentID),
            from: webView,
            generation: 1
        )
        XCTAssertNil(signposter.endCalls.first { $0.token == replacementToken })

        session.handleUsefulContent(
            NotionUsefulContentMessage(state: .ready, documentID: currentDocumentID),
            from: webView,
            generation: 1
        )
        XCTAssertEqual(
            signposter.endCalls.first { $0.token == replacementToken }?.outcome,
            .success
        )
    }

    func testReadinessWaitsForSameDocumentResolvedPageAdoption() throws {
        let signposter = PerformanceSignposterSpy()
        let documentID = UUID()
        let first = try makePage(id: firstPageID, title: "First")
        let resolved = try makePage(id: secondPageID, title: "Resolved")
        let session = NotionWebSession(
            loadRequest: { _, _ in },
            webViewFactory: { TrustedURLWebView(url: resolved.canonicalURL) },
            usefulContentDocumentIdentifierReader: { _, completion in
                completion(documentID)
            },
            performanceSignposter: signposter
        )
        session.activate(page: first)
        let webView = try XCTUnwrap(session.webView)
        session.webView(webView, didCommit: nil)
        let token = try XCTUnwrap(
            signposter.beginRecords.last { $0.operation == .commitToUsefulContent }?.token
        )

        session.handleUsefulContent(
            NotionUsefulContentMessage(state: .ready, documentID: documentID),
            from: webView,
            generation: 1
        )
        XCTAssertNil(signposter.endCalls.first { $0.token == token })

        session.adoptResolvedPage(at: resolved.canonicalURL, from: webView)

        XCTAssertEqual(signposter.endCalls.first { $0.token == token }?.outcome, .success)
    }

    func testSelectingPinnedPageCreatesAndLoadsLiveWebView() throws {
        var requests: [URLRequest] = []
        let session = NotionWebSession(loadRequest: { _, request in requests.append(request) })
        let page = try makePage(id: firstPageID, title: "Roadmap")

        session.activate(page: page)

        XCTAssertEqual(session.activePage?.pageID, firstPageID)
        XCTAssertNotNil(session.webView)
        XCTAssertEqual(requests.map(\.url), [page.canonicalURL])
        XCTAssertEqual(session.state, .loading)
    }

    func testActivateDeduplicatesSamePageSelectionWithoutReloading() throws {
        var requests: [URLRequest] = []
        let session = NotionWebSession(loadRequest: { _, request in requests.append(request) })
        let page = try makePage(id: firstPageID, title: "Roadmap")

        session.activate(page: page)
        session.activate(page: page)

        XCTAssertEqual(session.activePage?.pageID, firstPageID)
        XCTAssertEqual(requests.map(\.url), [page.canonicalURL])
        XCTAssertEqual(session.state, .loading)
        XCTAssertNotNil(session.webView)
    }

    func testCreateNewPageLoadsNotionNewRouteOnceUntilNavigationCompletes() throws {
        var requests: [URLRequest] = []
        let session = NotionWebSession(loadRequest: { _, request in requests.append(request) })
        let page = try makePage(id: firstPageID, title: "Roadmap")
        session.activate(page: page)
        requests.removeAll()

        session.createNewPage()
        session.createNewPage()

        XCTAssertEqual(requests.map(\.url), [NotionWebSession.newPageURL])
        XCTAssertTrue(session.isCreatingNewPage)
        XCTAssertEqual(session.state, .loading)
    }

    func testCreateNewPageCanRetryAfterFailure() throws {
        var requests: [URLRequest] = []
        let session = NotionWebSession(loadRequest: { _, request in requests.append(request) })
        session.createNewPage()
        let webView = try XCTUnwrap(session.webView)
        session.webView(
            webView,
            didFailProvisionalNavigation: nil,
            withError: NSError(domain: "Test", code: 1)
        )
        XCTAssertFalse(session.isCreatingNewPage)
        requests.removeAll()

        session.createNewPage()

        XCTAssertEqual(requests.map(\.url), [NotionWebSession.newPageURL])
        XCTAssertTrue(session.isCreatingNewPage)
    }

    func testPresentCommandPaletteFocusesWebViewAndSendsShortcut() throws {
        var focused: WKWebView?
        var shortcutTargets: [WKWebView] = []
        let session = NotionWebSession(
            loadRequest: { _, _ in },
            focusWebView: { focused = $0 },
            commandPaletteShortcutSender: { shortcutTargets.append($0) }
        )
        session.activate(page: try makePage(id: firstPageID, title: "Roadmap"))
        session.presentCommandPalette()

        XCTAssertIdentical(focused, session.webView)
        XCTAssertEqual(shortcutTargets.count, 1)
        XCTAssertIdentical(shortcutTargets.first, session.webView)
    }

    func testCreateNewPageKeepsCurrentPageIdentitySoResolvedPageCanBeAdopted() throws {
        var resolvedPages: [NotionPageReference] = []
        let session = NotionWebSession()
        session.onPageResolved = { resolvedPages.append($0) }
        try session.activate(page: makePage(id: firstPageID, title: "Roadmap"))
        resolvedPages.removeAll()

        session.createNewPage()
        XCTAssertTrue(session.isCreatingNewPage)

        let webView = try XCTUnwrap(session.webView)
        try webView.load(
            URLRequest(
                url: XCTUnwrap(
                    URL(string: "https://www.notion.so/New-Page-\(secondPageID)")
                )
            )
        )

        XCTAssertEqual(session.activePage?.pageID, secondPageID)
        XCTAssertFalse(session.isCreatingNewPage)
        XCTAssertEqual(resolvedPages.map(\.pageID), [secondPageID])
    }

    func testActivateReloadsWhenSamePageIDUsesDifferentCanonicalRoute() throws {
        var requests: [URLRequest] = []
        let session = NotionWebSession(loadRequest: { _, request in requests.append(request) })
        let oldPage = try NotionPageReference(
            validating: XCTUnwrap(URL(string: "https://www.notion.so/Roadmap-\(firstPageID)"))
        )
        let correctedPage = try NotionPageReference(
            validating: XCTUnwrap(URL(string: "https://www.notion.so/acme/Roadmap-\(firstPageID)"))
        )

        session.activate(page: oldPage)
        session.activate(page: correctedPage)

        XCTAssertEqual(requests.map(\.url), [oldPage.canonicalURL, correctedPage.canonicalURL])
        XCTAssertEqual(session.activePage, correctedPage)
    }

    func testReloadPinnedPageForceLoadsCanonicalURLForActivePage() throws {
        var requests: [URLRequest] = []
        let session = NotionWebSession(loadRequest: { _, request in requests.append(request) })
        let page = try makePage(id: firstPageID, title: "Roadmap")

        session.activate(page: page)
        session.reloadPinnedPage(page)

        XCTAssertEqual(requests.map(\.url), [page.canonicalURL, page.canonicalURL])
        XCTAssertEqual(session.activePage, page)
        XCTAssertEqual(session.state, .loading)
    }

    func testActivateReplacesTheActivePage() throws {
        var requests: [URLRequest] = []
        let session = NotionWebSession(loadRequest: { _, request in requests.append(request) })
        let firstPage = try makePage(id: firstPageID, title: "Roadmap")
        let secondPage = try makePage(id: secondPageID, title: "Notes")

        session.activate(page: firstPage)
        session.activate(page: secondPage)

        XCTAssertEqual(session.activePage?.pageID, secondPageID)
        XCTAssertEqual(requests.map(\.url), [firstPage.canonicalURL, secondPage.canonicalURL])
        XCTAssertNotNil(session.webView)
    }

    func testPageSwitchCapturesOutgoingStateReusesViewAndRestoresItOnReturn() throws {
        let signposter = PerformanceSignposterSpy()
        var createdWebViews: [WKWebView] = []
        var requests: [(WKWebView, URL?)] = []
        var stoppedWebViews: [WKWebView] = []
        var endedEditing: [WKWebView] = []
        var capturedStates = ["first-state", "second-state"]
        var restoredStates: [(WKWebView, String)] = []
        var capturedRestorations: [DurablePageRestoration] = []
        let session = NotionWebSession(
            loadRequest: { webView, request in requests.append((webView, request.url)) },
            webViewFactory: {
                let webView = WKWebView()
                createdWebViews.append(webView)
                return webView
            },
            stopLoading: { stoppedWebViews.append($0) },
            interactionStateReader: { _ in capturedStates.removeFirst() },
            interactionStateWriter: { webView, state in
                if let state = state as? String {
                    restoredStates.append((webView, state))
                }
            },
            endEditing: { endedEditing.append($0) },
            performanceSignposter: signposter
        )
        session.onRestorationCaptured = { capturedRestorations.append($0) }
        let first = try makePage(id: firstPageID, title: "First")
        let second = try makePage(id: secondPageID, title: "Second")

        session.activate(page: first)
        let webView = try XCTUnwrap(session.webView)
        session.activate(page: second)
        session.activate(page: first)

        XCTAssertIdentical(session.webView, webView)
        XCTAssertEqual(createdWebViews.count, 1)
        XCTAssertEqual(
            signposter.beginCalls.filter { $0 == .webViewConstruction }.count,
            1,
            "Switching pages must navigate the live view, not construct another one"
        )
        XCTAssertTrue(requests.allSatisfy { $0.0 === webView })
        XCTAssertEqual(requests.map(\.1), [first.canonicalURL, second.canonicalURL])
        XCTAssertTrue(stoppedWebViews.isEmpty)
        XCTAssertEqual(endedEditing, [webView, webView])
        XCTAssertEqual(restoredStates.map(\.1), ["first-state"])
        XCTAssertIdentical(restoredStates.first?.0, webView)
        XCTAssertEqual(capturedRestorations.map(\.pageID), [firstPageID, secondPageID])
        XCTAssertTrue(webView.navigationDelegate === session)
        XCTAssertFalse(webView.configuration.userContentController.userScripts.isEmpty)
        XCTAssertEqual(session.state, .loading)
    }

    func testPageSelectedWhileHiddenReusesViewAndRestoresOnShow() throws {
        let signposter = PerformanceSignposterSpy()
        var requests: [URL?] = []
        var restoredStates: [(WKWebView, String)] = []
        let session = NotionWebSession(
            loadRequest: { _, request in requests.append(request.url) },
            interactionStateReader: { _ in "first-state" },
            interactionStateWriter: { webView, state in
                if let state = state as? String {
                    restoredStates.append((webView, state))
                }
            },
            performanceSignposter: signposter
        )
        let first = try makePage(id: firstPageID, title: "First")
        let second = try makePage(id: secondPageID, title: "Second")
        session.activate(page: first)
        session.activate(page: second)
        let webView = try XCTUnwrap(session.webView)
        session.panelDidHide()
        requests.removeAll()

        session.activate(page: first)

        XCTAssertTrue(requests.isEmpty, "A hidden switch must not load until the panel shows")
        XCTAssertTrue(restoredStates.isEmpty)
        XCTAssertIdentical(session.webView, webView)
        XCTAssertEqual(session.state, .suspended)

        session.panelDidShow()

        XCTAssertIdentical(session.webView, webView)
        XCTAssertEqual(restoredStates.map(\.1), ["first-state"])
        XCTAssertIdentical(restoredStates.first?.0, webView)
        XCTAssertTrue(requests.isEmpty)
        XCTAssertEqual(session.state, .loading)
        XCTAssertEqual(
            signposter.beginCalls.filter { $0 == .webViewConstruction }.count,
            1
        )
    }

    func testSwitchingBetweenPageAndCustomURLReusesTheLiveView() throws {
        var requests: [(WKWebView, URL?)] = []
        var creationCount = 0
        let session = NotionWebSession(
            loadRequest: { webView, request in requests.append((webView, request.url)) },
            webViewFactory: {
                creationCount += 1
                return WKWebView()
            },
            interactionStateReader: { _ in nil }
        )
        let page = try makePage(id: firstPageID, title: "Roadmap")
        let pin = try CustomPinnedURL(validatingString: "https://canvas.example.edu/courses/12")

        session.activate(page: page)
        let webView = try XCTUnwrap(session.webView)
        session.activate(customURL: pin)
        session.activate(page: page)

        XCTAssertEqual(creationCount, 1)
        XCTAssertIdentical(session.webView, webView)
        XCTAssertTrue(requests.allSatisfy { $0.0 === webView })
        XCTAssertEqual(requests.map(\.1), [page.canonicalURL, pin.canonicalURL, page.canonicalURL])
    }

    func testFailedSwitchThatRevertsToOutgoingURLDoesNotReadoptOutgoingPage() throws {
        let webView = MutableURLWebView()
        var resolvedPages: [NotionPageReference] = []
        let session = NotionWebSession(
            loadRequest: { _, _ in },
            webViewFactory: { webView }
        )
        session.onPageResolved = { resolvedPages.append($0) }
        let first = try makePage(id: firstPageID, title: "First")
        let second = try makePage(id: secondPageID, title: "Second")
        session.activate(page: first)
        webView.publishURL(first.canonicalURL)
        session.webView(webView, didCommit: nil)
        session.webView(webView, didFinish: nil)
        resolvedPages.removeAll()

        session.activate(page: second)
        webView.publishURL(second.canonicalURL)
        // WebKit reports the committed document's URL again when the new load fails.
        webView.publishURL(first.canonicalURL)
        session.webView(
            webView,
            didFailProvisionalNavigation: nil,
            withError: NSError(domain: "Test", code: 1)
        )

        XCTAssertEqual(session.activePage?.pageID, secondPageID)
        XCTAssertFalse(resolvedPages.contains { $0.pageID == firstPageID })
    }

    func testInPageNavigationBackToOutgoingPageIsAdoptedAfterSwitchCommits() throws {
        let webView = MutableURLWebView()
        var resolvedPages: [NotionPageReference] = []
        let session = NotionWebSession(
            loadRequest: { _, _ in },
            webViewFactory: { webView }
        )
        session.onPageResolved = { resolvedPages.append($0) }
        let first = try makePage(id: firstPageID, title: "First")
        let second = try makePage(id: secondPageID, title: "Second")
        session.activate(page: first)
        webView.publishURL(first.canonicalURL)
        session.webView(webView, didCommit: nil)
        session.activate(page: second)
        webView.publishURL(second.canonicalURL)
        session.webView(webView, didCommit: nil)
        session.webView(webView, didFinish: nil)
        resolvedPages.removeAll()

        webView.publishURL(first.canonicalURL)

        XCTAssertEqual(session.activePage?.pageID, firstPageID)
        XCTAssertEqual(resolvedPages.map(\.pageID), [firstPageID])
    }

    func testDurableRestorationLoadsValidatedLastURLAndAppliesScrollAfterFinish() throws {
        var requests: [URLRequest] = []
        var appliedRestorations: [DurablePageRestoration] = []
        let page = try makePage(id: firstPageID, title: "Roadmap")
        let lastURL = try XCTUnwrap(
            URL(string: "\(page.canonicalURL.absoluteString)?pvs=4")
        )
        let restoration = try DurablePageRestoration(
            pageID: page.pageID,
            validatingLastURL: lastURL,
            scrollX: 3,
            scrollY: 400,
            scrollProgress: 0.6,
            updatedAt: Date(timeIntervalSince1970: 1000)
        )
        let session = NotionWebSession(
            loadRequest: { _, request in requests.append(request) },
            scrollRestorer: { _, restoration in
                appliedRestorations.append(restoration)
            }
        )

        session.activate(page: page, restoration: restoration)
        let webView = try XCTUnwrap(session.webView)
        session.webView(webView, didFinish: nil)

        XCTAssertEqual(requests.map(\.url), [lastURL])
        XCTAssertEqual(appliedRestorations, [restoration])
    }

    func testFailedDurableURLFallsBackToCanonicalPageOnlyOnce() throws {
        var requests: [URLRequest] = []
        let page = try makePage(id: firstPageID, title: "Roadmap")
        let savedURL = try XCTUnwrap(
            URL(string: "\(page.canonicalURL.absoluteString)?pvs=4")
        )
        let restoration = try DurablePageRestoration(
            pageID: page.pageID,
            validatingLastURL: savedURL,
            scrollX: 0,
            scrollY: 100,
            scrollProgress: 0.2,
            updatedAt: Date()
        )
        let session = NotionWebSession(
            loadRequest: { _, request in requests.append(request) }
        )
        session.activate(page: page, restoration: restoration)
        let webView = try XCTUnwrap(session.webView)
        let error = NSError(domain: "Test", code: 1)

        session.webView(webView, didFailProvisionalNavigation: nil, withError: error)
        session.webView(webView, didFailProvisionalNavigation: nil, withError: error)

        XCTAssertEqual(requests.map(\.url), [savedURL, page.canonicalURL])
        guard case .failed = session.state else {
            return XCTFail("Expected the canonical fallback failure to be published")
        }
    }

    func testInteractionSnapshotEvictionKeepsDurableFallback() throws {
        var requests: [URLRequest] = []
        let first = try makePage(id: firstPageID, title: "First")
        let second = try makePage(id: secondPageID, title: "Second")
        let session = NotionWebSession(
            loadRequest: { _, request in requests.append(request) },
            interactionStateReader: { _ in "opaque" }
        )

        session.activate(page: first)
        session.activate(page: second)
        session.evictInteractionSnapshots(retaining: [])
        session.activate(page: first)

        XCTAssertEqual(requests.last?.url, first.canonicalURL)
    }

    func testScrollBridgeAcceptsOnlyStrictMainFrameNotionMessages() {
        let body: [String: Any] = [
            "x": 4.0,
            "y": 120.0,
            "progress": 0.5,
        ]

        XCTAssertEqual(
            NotionScrollBridge.snapshot(
                from: body,
                isMainFrame: true,
                scheme: "https",
                host: "www.notion.com"
            ),
            NotionScrollSnapshot(x: 4, y: 120, progress: 0.5)
        )
        XCTAssertNil(
            NotionScrollBridge.snapshot(
                from: body,
                isMainFrame: false,
                scheme: "https",
                host: "app.notion.com"
            )
        )
        XCTAssertNil(
            NotionScrollBridge.snapshot(
                from: body,
                isMainFrame: true,
                scheme: "https",
                host: "notion.example.com"
            )
        )
        XCTAssertNil(
            NotionScrollBridge.snapshot(
                from: ["x": 0, "y": 1, "progress": 2],
                isMainFrame: true,
                scheme: "https",
                host: "www.notion.so"
            )
        )
    }

    func testNavigationDelegatePublishesReadyAndFailureStates() throws {
        let session = NotionWebSession()
        let page = try makePage(id: firstPageID, title: "Roadmap")
        session.activate(page: page)

        let navigationDelegate = try XCTUnwrap(session as WKNavigationDelegate)
        let webView = try XCTUnwrap(session.webView)
        navigationDelegate.webView?(webView, didFinish: nil)
        XCTAssertEqual(session.state, .active)

        navigationDelegate.webView?(
            webView,
            didFailProvisionalNavigation: nil,
            withError: NSError(domain: "Test", code: 1, userInfo: [NSLocalizedDescriptionKey: "Offline"])
        )
        XCTAssertEqual(session.state, .failed("Notion couldn't load this page."))
    }

    func testCancelledNavigationDoesNotReplaceLoadingStateWithFailure() throws {
        let session = NotionWebSession()
        let page = try makePage(id: firstPageID, title: "Roadmap")
        session.activate(page: page)
        let navigationDelegate = try XCTUnwrap(session as WKNavigationDelegate)
        let webView = try XCTUnwrap(session.webView)

        navigationDelegate.webView?(
            webView,
            didFailProvisionalNavigation: nil,
            withError: NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)
        )

        XCTAssertEqual(session.state, .loading)
    }

    func testOfflineNavigationFailureEntersOfflineMode() throws {
        let session = NotionWebSession()
        try session.activate(page: makePage(id: firstPageID, title: "Roadmap"))
        let webView = try XCTUnwrap(session.webView)

        session.webView(
            webView,
            didFailProvisionalNavigation: nil,
            withError: NSError(
                domain: NSURLErrorDomain,
                code: NSURLErrorNotConnectedToInternet
            )
        )

        XCTAssertEqual(session.state, .offline)
    }

    func testOfflineProvisionalFailurePreservesDurableRestorationAndRetainsOfflineSnapshot() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("NotionWebSessionTests-OfflineSnap-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: tempDir)
        }
        let store = NotionPageSnapshotStore(directoryURL: tempDir)
        let capturedAt = Date(timeIntervalSince1970: 1_700_000_500)
        let snapshotImage = NSImage(size: NSSize(width: 80, height: 60))
        snapshotImage.lockFocus()
        NSColor.systemPurple.setFill()
        NSRect(x: 0, y: 0, width: 80, height: 60).fill()
        snapshotImage.unlockFocus()

        let page = try makePage(id: firstPageID, title: "Roadmap")
        let subURL = try XCTUnwrap(URL(string: "\(page.canonicalURL.absoluteString)?v=subview"))
        let restoration = try DurablePageRestoration(
            pageID: page.pageID,
            validatingLastURL: subURL,
            scrollX: 0,
            scrollY: 420,
            scrollProgress: 0.5,
            updatedAt: capturedAt
        )
        store.store(snapshotImage, for: page.pageID, capturedAt: capturedAt)

        var loadedRequests: [URLRequest] = []
        let connectivity = StaticNetworkConnectivityMonitor(status: .offline)
        let session = NotionWebSession(
            loadRequest: { _, request in loadedRequests.append(request) },
            snapshotStore: store,
            connectivityMonitor: connectivity
        )

        session.activate(page: page, restoration: restoration)
        XCTAssertEqual(loadedRequests.count, 1)
        XCTAssertEqual(loadedRequests[0].url, subURL)
        XCTAssertEqual(loadedRequests[0].cachePolicy, .returnCacheDataElseLoad)

        let webView = try XCTUnwrap(session.webView)
        session.webView(
            webView,
            didFailProvisionalNavigation: nil,
            withError: NSError(
                domain: NSURLErrorDomain,
                code: NSURLErrorNotConnectedToInternet
            )
        )

        // Must NOT trigger canonical fallback that wipes durable restoration.
        XCTAssertEqual(loadedRequests.count, 1)
        XCTAssertEqual(session.state, .offline)
        XCTAssertNil(session.coldWakeSnapshotImage)
        XCTAssertEqual(session.offlineSnapshot?.capturedAt, capturedAt)

        // Reconnecting automatically reloads the preserved sub-URL, not canonical fallback.
        connectivity.setStatus(.online)
        XCTAssertEqual(loadedRequests.count, 2)
        XCTAssertEqual(loadedRequests[1].url, subURL)
        XCTAssertEqual(loadedRequests[1].cachePolicy, .returnCacheDataElseLoad)
        XCTAssertNil(session.offlineSnapshot)
    }

    func testReconnectDefersReloadWhileHiddenAndReloadsOnShow() throws {
        var loadedURLs: [URL?] = []
        let connectivity = StaticNetworkConnectivityMonitor(status: .offline)
        let session = NotionWebSession(
            loadRequest: { _, request in loadedURLs.append(request.url) },
            connectivityMonitor: connectivity
        )
        let page = try makePage(id: firstPageID, title: "Roadmap")
        session.activate(page: page)
        let webView = try XCTUnwrap(session.webView)
        session.webView(
            webView,
            didFailProvisionalNavigation: nil,
            withError: NSError(
                domain: NSURLErrorDomain,
                code: NSURLErrorNotConnectedToInternet
            )
        )
        XCTAssertEqual(session.state, .offline)

        session.panelDidHide()
        connectivity.setStatus(.online)
        // Must not reload in the background while stashed.
        XCTAssertEqual(loadedURLs.count, 1)

        // Showing the panel triggers the deferred reconnect reload.
        session.panelDidShow()
        XCTAssertEqual(loadedURLs.count, 2)
        XCTAssertEqual(session.state, .loading)
    }

    func testOfflineReloadGuardProtectsActivePageUntilConfirmed() throws {
        var loadedURLs: [URL?] = []
        let connectivity = StaticNetworkConnectivityMonitor(status: .online)
        let session = NotionWebSession(
            loadRequest: { _, request in loadedURLs.append(request.url) },
            connectivityMonitor: connectivity
        )
        let page = try makePage(id: firstPageID, title: "Roadmap")
        session.activate(page: page)
        let webView = try XCTUnwrap(session.webView)
        session.webView(webView, didFinish: nil)
        XCTAssertEqual(session.state, .active)
        XCTAssertEqual(loadedURLs.count, 1)

        connectivity.setStatus(.offline)
        XCTAssertTrue(session.isNetworkOffline)

        // Reload on a live page while offline asks for confirmation instead of wiping.
        session.reloadPinnedPage(page)
        XCTAssertTrue(session.offlineReloadConfirmationPending)
        XCTAssertEqual(session.state, .active)
        XCTAssertEqual(loadedURLs.count, 1)

        session.dismissOfflineReloadConfirmation()
        XCTAssertFalse(session.offlineReloadConfirmationPending)

        // Explicit confirmation forces the reload.
        session.reloadPinnedPage(page)
        XCTAssertTrue(session.offlineReloadConfirmationPending)
        session.confirmOfflineReload()
        XCTAssertFalse(session.offlineReloadConfirmationPending)
        XCTAssertEqual(loadedURLs.count, 2)
        XCTAssertEqual(session.state, .loading)
    }

    func testOfflineSkipsPrewarmRedirectsNewPageAndParksAnyActivePageInHotPool() throws {
        var loadedURLs: [URL?] = []
        var offlineNewPageRequests = 0
        let connectivity = StaticNetworkConnectivityMonitor(status: .offline)
        let session = NotionWebSession(
            loadRequest: { _, request in loadedURLs.append(request.url) },
            hotWebViewPoolCapacity: 2,
            connectivityMonitor: connectivity
        )
        session.onOfflineNewPageRequested = { offlineNewPageRequests += 1 }
        let firstPage = try makePage(id: firstPageID, title: "First")
        let secondPage = try makePage(id: secondPageID, title: "Second")

        // Stashed prewarm is skipped while offline.
        session.panelDidHide()
        session.activate(page: firstPage)
        session.prewarmIfEvicted()
        XCTAssertTrue(loadedURLs.isEmpty)

        // New Page while offline routes to Scratchpad instead of notion.so/new.
        session.createNewPage()
        XCTAssertEqual(offlineNewPageRequests, 1)
        XCTAssertTrue(loadedURLs.isEmpty)

        // Switching away from an active page while offline parks it even without
        // explicit hotPoolEligiblePageIDs so returning back stays instant.
        session.panelDidShow()
        let firstWebView = try XCTUnwrap(session.webView)
        session.webView(firstWebView, didFinish: nil)
        XCTAssertEqual(session.state, .active)

        session.activate(page: secondPage)
        XCTAssertEqual(session.webViewPoolCount, 2)
        XCTAssertEqual(session.inactivePooledPageIDs, [firstPage.pageID])
    }

    func testAppendMarkdownToActivePageFallsBackToPageAppendWhenNoCursorIsActive() throws {
        let page = try makePage(id: firstPageID, title: "Roadmap")
        let webView = TrustedURLWebView(url: page.canonicalURL)
        var evaluations: [NotionEditorSelectionEvaluation] = []
        let session = NotionWebSession(
            webView: webView,
            loadRequest: { _, _ in },
            selectionEvaluator: { _, evaluation, completion in
                evaluations.append(evaluation)
                switch evaluation {
                case .capture:
                    completion(.success(nil))
                case .appendMarkdownToPage:
                    completion(.success(true))
                case .restore, .insert, .pasteMarkdown:
                    completion(.success(false))
                }
            }
        )
        session.activate(page: page)
        session.webView(webView, didFinish: nil)
        XCTAssertTrue(session.canAcceptScratchpadInsertion)

        var inserted = false
        session.appendMarkdownToActivePage("## Note\n\nHello") { inserted = $0 }

        XCTAssertTrue(inserted)
        XCTAssertEqual(evaluations, [.capture, .appendMarkdownToPage("## Note\n\nHello")])
    }

    func testOfflineClassificationRejectsUnrelatedAndCancelledFailures() {
        XCTAssertTrue(
            NotionWebSession.isOfflineNavigationError(
                NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost)
            )
        )
        XCTAssertFalse(
            NotionWebSession.isOfflineNavigationError(
                NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)
            )
        )
        XCTAssertFalse(
            NotionWebSession.isOfflineNavigationError(NSError(domain: "Test", code: 1))
        )
    }

    func testOpenInBrowserUsesTheActivePageURL() throws {
        var openedURLs: [URL] = []
        let session = NotionWebSession(openURL: { openedURLs.append($0) })
        let page = try makePage(id: firstPageID, title: "Roadmap")

        session.activate(page: page)
        session.openInBrowser()

        XCTAssertEqual(openedURLs, [page.canonicalURL])
    }

    func testLivePageUsesPersistentStoreAndSuspendsInactiveScheduling() throws {
        let session = NotionWebSession(loadRequest: { _, _ in })

        try session.activate(page: makePage(id: firstPageID, title: "Roadmap"))

        let configuration = try XCTUnwrap(session.webView).configuration
        XCTAssertTrue(configuration.websiteDataStore === WKWebsiteDataStore.default())
        XCTAssertEqual(configuration.preferences.inactiveSchedulingPolicy, .suspend)
    }

    func testHidingPanelEndsEditingPausesDetachesAndKeepsWebViewWarm() throws {
        var pausedWebViews: [WKWebView] = []
        let session = NotionWebSession(
            loadRequest: { _, _ in },
            pauseMedia: { pausedWebViews.append($0) }
        )
        try session.activate(page: makePage(id: firstPageID, title: "Roadmap"))
        let webView = try XCTUnwrap(session.webView)
        let container = NSView()
        container.addSubview(webView)
        session.handleEditorActivity(.typingStarted)

        session.panelDidHide()

        XCTAssertEqual(session.state, .suspended)
        XCTAssertFalse(session.isTypingInPage)
        XCTAssertTrue(webView.superview === container)
        XCTAssertEqual(pausedWebViews, [webView])
        XCTAssertTrue(session.webView === webView)
    }

    func testRetainedPageCaptureSuspendsThenFocusesAndRestoresSelectionOnShow() throws {
        var captureCompletion: (@MainActor (Result<Any?, Error>) -> Void)?
        var evaluations: [NotionEditorSelectionEvaluation] = []
        var focusedWebViews: [WKWebView] = []
        let page = try makePage(id: firstPageID, title: "Roadmap")
        let webView = WKWebView()
        webView.load(URLRequest(url: page.canonicalURL))
        let container = NSView()
        container.addSubview(webView)
        let session = NotionWebSession(
            webView: webView,
            loadRequest: { _, _ in },
            selectionEvaluator: { _, evaluation, completion in
                evaluations.append(evaluation)
                switch evaluation {
                case .capture:
                    captureCompletion = completion
                case .restore:
                    completion(.success(true))
                case .insert:
                    XCTFail("Unexpected insertion evaluation")
                    completion(.success(false))
                case .pasteMarkdown, .appendMarkdownToPage:
                    XCTFail("Unexpected markdown paste evaluation")
                    completion(.success(false))
                }
            },
            scheduleAfterAttachment: { $0() },
            focusWebView: { focusedWebViews.append($0) }
        )
        session.activate(page: page)
        let navigationDelegate = try XCTUnwrap(session as WKNavigationDelegate)
        navigationDelegate.webView?(webView, didFinish: nil)

        session.panelDidHide()

        XCTAssertEqual(session.state, .active)
        XCTAssertTrue(webView.superview === container)
        XCTAssertEqual(evaluations, [.capture])

        captureCompletion?(.success(validSelectionSnapshotValue()))

        XCTAssertEqual(session.state, .suspended)
        XCTAssertTrue(webView.superview === container)

        session.panelDidShow()

        XCTAssertTrue(session.webView === webView)
        XCTAssertEqual(session.state, .active)
        XCTAssertEqual(focusedWebViews, [webView])
        XCTAssertEqual(evaluations.count, 2)
        guard case .restore = evaluations.last else {
            return XCTFail("Expected the captured selection to be restored")
        }
    }

    func testStalledSelectionCaptureSuspendsAndIgnoresLateResult() throws {
        var captureCompletion: (@MainActor (Result<Any?, Error>) -> Void)?
        var evaluations: [NotionEditorSelectionEvaluation] = []
        var timeout: (@MainActor () -> Void)?
        let page = try makePage(id: firstPageID, title: "Roadmap")
        let webView = WKWebView()
        webView.load(URLRequest(url: page.canonicalURL))
        let session = NotionWebSession(
            webView: webView,
            loadRequest: { _, _ in },
            selectionEvaluator: { _, evaluation, completion in
                evaluations.append(evaluation)
                if case .capture = evaluation {
                    captureCompletion = completion
                } else {
                    completion(.success(true))
                }
            },
            scheduleCaptureTimeout: { _, action in
                timeout = action
                return AnyCancellable {}
            },
            scheduleAfterAttachment: { $0() }
        )
        session.activate(page: page)
        let navigationDelegate = try XCTUnwrap(session as WKNavigationDelegate)
        navigationDelegate.webView?(webView, didFinish: nil)

        session.panelDidHide()
        let fire = try XCTUnwrap(timeout)
        fire()
        XCTAssertEqual(session.state, .suspended)
        captureCompletion?(.success(validSelectionSnapshotValue()))
        session.panelDidShow()

        XCTAssertEqual(session.state, .active)
        XCTAssertTrue(session.webView === webView)
        XCTAssertEqual(evaluations, [.capture])
    }

    func testShowingPanelBeforeCaptureCompletesPreventsLateSuspensionAndRestore() throws {
        var captureCompletion: (@MainActor (Result<Any?, Error>) -> Void)?
        var evaluations: [NotionEditorSelectionEvaluation] = []
        var focusCount = 0
        let page = try makePage(id: firstPageID, title: "Roadmap")
        let webView = WKWebView()
        webView.load(URLRequest(url: page.canonicalURL))
        let session = NotionWebSession(
            webView: webView,
            loadRequest: { _, _ in },
            selectionEvaluator: { _, evaluation, completion in
                evaluations.append(evaluation)
                if case .capture = evaluation {
                    captureCompletion = completion
                } else {
                    completion(.success(true))
                }
            },
            scheduleAfterAttachment: { $0() },
            focusWebView: { _ in focusCount += 1 }
        )
        session.activate(page: page)
        let navigationDelegate = try XCTUnwrap(session as WKNavigationDelegate)
        navigationDelegate.webView?(webView, didFinish: nil)

        session.panelDidHide()
        session.panelDidShow()
        captureCompletion?(.success(validSelectionSnapshotValue()))

        XCTAssertEqual(session.state, .active)
        XCTAssertTrue(session.webView === webView)
        XCTAssertEqual(focusCount, 1)
        XCTAssertEqual(evaluations, [.capture])
    }

    func testMissingMalformedAndFailedCaptureUseFocusOnlyFallback() throws {
        let results: [Result<Any?, Error>] = [
            .success(nil),
            .success(["version": 1, "token": "missing-paths"]),
            .failure(TestSelectionError.evaluationFailed),
        ]

        for result in results {
            var evaluations: [NotionEditorSelectionEvaluation] = []
            var focusCount = 0
            let page = try makePage(id: firstPageID, title: "Roadmap")
            let webView = WKWebView()
            webView.load(URLRequest(url: page.canonicalURL))
            let session = NotionWebSession(
                webView: webView,
                loadRequest: { _, _ in },
                selectionEvaluator: { _, evaluation, completion in
                    evaluations.append(evaluation)
                    switch evaluation {
                    case .capture:
                        completion(result)
                    case .restore:
                        completion(.success(true))
                    case .insert:
                        XCTFail("Unexpected insertion evaluation")
                        completion(.success(false))
                    case .pasteMarkdown, .appendMarkdownToPage:
                        XCTFail("Unexpected markdown paste evaluation")
                        completion(.success(false))
                    }
                },
                scheduleAfterAttachment: { $0() },
                focusWebView: { _ in focusCount += 1 }
            )
            session.activate(page: page)
            let navigationDelegate = try XCTUnwrap(session as WKNavigationDelegate)
            navigationDelegate.webView?(webView, didFinish: nil)

            session.panelDidHide()
            session.panelDidShow()

            XCTAssertEqual(session.state, .active)
            XCTAssertEqual(focusCount, 1)
            XCTAssertEqual(evaluations, [.capture])
        }
    }

    func testNavigationInvalidatesCapturedSelectionBeforeRetainedShow() throws {
        let page = try makePage(id: firstPageID, title: "Roadmap")
        let webView = WKWebView()
        webView.load(URLRequest(url: page.canonicalURL))
        let recorder = SelectionEvaluationRecorder(
            captureResult: .success(validSelectionSnapshotValue())
        )
        let session = NotionWebSession(
            webView: webView,
            loadRequest: { _, _ in },
            selectionEvaluator: recorder.evaluate,
            scheduleAfterAttachment: { $0() },
            focusWebView: { _ in }
        )
        session.activate(page: page)
        let navigationDelegate = try XCTUnwrap(session as WKNavigationDelegate)
        navigationDelegate.webView?(webView, didFinish: nil)
        session.panelDidHide()

        navigationDelegate.webView?(webView, didStartProvisionalNavigation: nil)
        session.panelDidShow()

        XCTAssertEqual(recorder.restoreCount, 0)
        XCTAssertEqual(session.state, .loading)
    }

    func testReloadInvalidatesCapturedSelectionBeforeRetainedShow() throws {
        let page = try makePage(id: firstPageID, title: "Roadmap")
        let webView = WKWebView()
        webView.load(URLRequest(url: page.canonicalURL))
        let recorder = SelectionEvaluationRecorder(
            captureResult: .success(validSelectionSnapshotValue())
        )
        let session = NotionWebSession(
            webView: webView,
            loadRequest: { _, _ in },
            selectionEvaluator: recorder.evaluate,
            scheduleAfterAttachment: { $0() },
            focusWebView: { _ in }
        )
        session.activate(page: page)
        let navigationDelegate = try XCTUnwrap(session as WKNavigationDelegate)
        navigationDelegate.webView?(webView, didFinish: nil)
        session.panelDidHide()

        session.reload()
        session.panelDidShow()

        XCTAssertEqual(recorder.restoreCount, 0)
    }

    func testSavedCursorAdvancesAcrossOrderedInsertions() throws {
        let page = try makePage(id: firstPageID, title: "Roadmap")
        let webView = TrustedURLWebView(url: page.canonicalURL)
        var evaluations: [NotionEditorSelectionEvaluation] = []
        let session = NotionWebSession(
            webView: webView,
            loadRequest: { _, _ in },
            selectionEvaluator: { _, evaluation, completion in
                evaluations.append(evaluation)
                switch evaluation {
                case .capture:
                    completion(.success(self.validSelectionSnapshotValue(token: "initial")))
                case .restore:
                    completion(.success(true))
                case let .insert(text, _):
                    completion(.success(self.validSelectionSnapshotValue(token: "after-\(text)")))
                case let .pasteMarkdown(text, _):
                    completion(.success(self.validSelectionSnapshotValue(token: "after-\(text)")))
                case .appendMarkdownToPage:
                    completion(.success(true))
                }
            }
        )
        session.activate(page: page)
        var remembered = false
        var insertionResults: [Bool] = []

        session.rememberCurrentEditorCursor { remembered = $0 }
        session.insertAtSavedEditorCursor("alpha") { insertionResults.append($0) }
        session.insertAtSavedEditorCursor("beta") { insertionResults.append($0) }

        XCTAssertTrue(remembered)
        XCTAssertEqual(insertionResults, [true, true])
        XCTAssertEqual(evaluations.count, 3)
        guard case let .insert(_, firstSnapshot) = evaluations[1],
              case let .insert(_, secondSnapshot) = evaluations[2]
        else {
            return XCTFail("Expected two insertion evaluations")
        }
        XCTAssertEqual(firstSnapshot.token, "initial")
        XCTAssertEqual(secondSnapshot.token, "after-alpha")
    }

    func testPendingCursorCaptureCannotArmAfterInvalidation() throws {
        let page = try makePage(id: firstPageID, title: "Roadmap")
        let webView = TrustedURLWebView(url: page.canonicalURL)
        var captureCompletion: NotionEditorSelectionEvaluationCompletion?
        var results: [Bool] = []
        let session = NotionWebSession(
            webView: webView,
            loadRequest: { _, _ in },
            selectionEvaluator: { _, evaluation, completion in
                switch evaluation {
                case .capture:
                    captureCompletion = completion
                case .restore:
                    completion(.success(true))
                case .insert:
                    completion(.success(self.validSelectionSnapshotValue(token: "advanced")))
                case .pasteMarkdown:
                    completion(.success(self.validSelectionSnapshotValue(token: "advanced")))
                case .appendMarkdownToPage:
                    completion(.success(true))
                }
            }
        )
        session.activate(page: page)

        session.rememberCurrentEditorCursor { results.append($0) }
        session.reloadPinnedPage(page)
        captureCompletion?(.success(validSelectionSnapshotValue(token: "stale")))
        session.insertAtSavedEditorCursor("must not insert") { results.append($0) }

        XCTAssertEqual(results, [false, false])
    }

    func testNavigationWhileCapturePendingCancelsCaptureAndSuspendsImmediately() throws {
        let page = try makePage(id: firstPageID, title: "Roadmap")
        let webView = WKWebView()
        webView.load(URLRequest(url: page.canonicalURL))
        let container = NSView()
        container.addSubview(webView)
        let recorder = SelectionEvaluationRecorder()
        let session = NotionWebSession(
            webView: webView,
            loadRequest: { _, _ in },
            selectionEvaluator: recorder.evaluate,
            scheduleAfterAttachment: { $0() },
            focusWebView: { _ in }
        )
        session.activate(page: page)
        let navigationDelegate = try XCTUnwrap(session as WKNavigationDelegate)
        navigationDelegate.webView?(webView, didFinish: nil)
        session.panelDidHide()

        navigationDelegate.webView?(webView, didStartProvisionalNavigation: nil)

        XCTAssertEqual(session.state, .suspended)
        XCTAssertTrue(webView.superview === container)

        recorder.captureCompletion?(.success(validSelectionSnapshotValue()))
        session.panelDidShow()

        XCTAssertEqual(recorder.restoreCount, 0)
        XCTAssertEqual(session.state, .loading)
    }

    func testPageReplacementNeverRestoresPriorPageSelection() throws {
        let firstPage = try makePage(id: firstPageID, title: "Roadmap")
        let secondPage = try makePage(id: secondPageID, title: "Notes")
        let webView = WKWebView()
        webView.load(URLRequest(url: firstPage.canonicalURL))
        let recorder = SelectionEvaluationRecorder(
            captureResult: .success(validSelectionSnapshotValue())
        )
        let session = NotionWebSession(
            webView: webView,
            loadRequest: { _, _ in },
            selectionEvaluator: recorder.evaluate,
            scheduleAfterAttachment: { $0() },
            focusWebView: { _ in }
        )
        session.activate(page: firstPage)
        let navigationDelegate = try XCTUnwrap(session as WKNavigationDelegate)
        navigationDelegate.webView?(webView, didFinish: nil)
        session.panelDidHide()

        session.activate(page: secondPage)
        session.panelDidShow()

        XCTAssertEqual(recorder.restoreCount, 0)
        XCTAssertEqual(session.activePage, secondPage)
    }

    func testEvictionNeverRestoresSelectionIntoReplacementWebView() throws {
        let page = try makePage(id: firstPageID, title: "Roadmap")
        let webView = WKWebView()
        webView.load(URLRequest(url: page.canonicalURL))
        let recorder = SelectionEvaluationRecorder(
            captureResult: .success(validSelectionSnapshotValue())
        )
        let session = NotionWebSession(
            webView: webView,
            loadRequest: { _, _ in },
            selectionEvaluator: recorder.evaluate,
            scheduleAfterAttachment: { $0() },
            focusWebView: { _ in }
        )
        session.activate(page: page)
        let navigationDelegate = try XCTUnwrap(session as WKNavigationDelegate)
        navigationDelegate.webView?(webView, didFinish: nil)
        session.panelDidHide()

        session.evictWarmWebView()
        session.panelDidShow()

        XCTAssertFalse(session.webView === webView)
        XCTAssertEqual(recorder.restoreCount, 0)
    }

    func testPressureEvictionCancelsUnfinishedRestorationBeforeNextShow() throws {
        let signposter = PerformanceSignposterSpy()
        let session = NotionWebSession(
            loadRequest: { _, _ in },
            performanceSignposter: signposter
        )
        try session.activate(page: makePage(id: firstPageID, title: "Roadmap"))
        let token = try XCTUnwrap(
            signposter.beginRecords.first { $0.operation == .notionSessionRestoration }?.token
        )
        session.panelDidHide()
        session.handleMemoryPressure(.warning)

        XCTAssertNil(session.webView)
        XCTAssertEqual(signposter.endCalls.filter { $0.token == token }.map(\.outcome), [.cancelled])

        session.panelDidShow()
        session.webView(try XCTUnwrap(session.webView), didFinish: nil)
        XCTAssertEqual(signposter.endCalls.filter { $0.token == token }.map(\.outcome), [.cancelled])
    }

    func testExplicitEvictionCleansUpSuspendedWebView() throws {
        var stoppedWebViews: [WKWebView] = []
        let session = NotionWebSession(
            loadRequest: { _, _ in },
            stopLoading: { stoppedWebViews.append($0) }
        )
        try session.activate(page: makePage(id: firstPageID, title: "Roadmap"))
        let webView = try XCTUnwrap(session.webView)
        session.panelDidHide()

        session.evictWarmWebView()

        XCTAssertNil(session.webView)
        XCTAssertEqual(session.state, .unloaded)
        XCTAssertEqual(stoppedWebViews, [webView])
        XCTAssertNil(webView.navigationDelegate)
        XCTAssertNil(webView.uiDelegate)
        XCTAssertTrue(webView.configuration.userContentController.userScripts.isEmpty)
    }

    func testConfiguredWebViewUsesSessionForNavigationAndUIRequests() {
        let webView = WKWebView()
        let session = NotionWebSession(webView: webView)

        XCTAssertTrue(webView.navigationDelegate === session)
        XCTAssertTrue(webView.uiDelegate === session)
        XCTAssertNotNil(session as WKUIDelegate)
    }

    func testIdleRendererTerminationReloadsCanonicalPageInSameWebView() throws {
        var createdWebViews: [WKWebView] = []
        var loads: [(WKWebView, URL?)] = []
        let session = NotionWebSession(
            loadRequest: { webView, request in
                loads.append((webView, request.url))
            },
            webViewFactory: {
                let webView = WKWebView()
                createdWebViews.append(webView)
                return webView
            }
        )
        let page = try makePage(id: firstPageID, title: "Roadmap")
        session.activate(page: page)
        let liveWebView = try XCTUnwrap(session.webView)
        session.webView(liveWebView, didFinish: nil)

        session.webViewWebContentProcessDidTerminate(liveWebView)

        XCTAssertTrue(session.webView === liveWebView)
        XCTAssertEqual(createdWebViews.count, 1)
        XCTAssertEqual(loads.map(\.1), [page.canonicalURL, page.canonicalURL])
        XCTAssertTrue(loads.allSatisfy { $0.0 === liveWebView })
        XCTAssertEqual(session.state, .loading)
        XCTAssertTrue(liveWebView.navigationDelegate === session)
        XCTAssertTrue(liveWebView.uiDelegate === session)

        session.webView(liveWebView, didFinish: nil)

        XCTAssertEqual(session.state, .active)
        XCTAssertTrue(session.webView === liveWebView)
    }

    func testNavigationTerminationRestartsOnlyCurrentCanonicalPage() throws {
        var loadedURLs: [URL?] = []
        let session = NotionWebSession(
            loadRequest: { _, request in loadedURLs.append(request.url) }
        )
        let page = try makePage(id: firstPageID, title: "Roadmap")
        session.activate(page: page)
        let webView = try XCTUnwrap(session.webView)

        session.webView(webView, didStartProvisionalNavigation: nil)
        session.webViewWebContentProcessDidTerminate(webView)

        XCTAssertEqual(loadedURLs, [page.canonicalURL, page.canonicalURL])
        XCTAssertTrue(session.webView === webView)
        XCTAssertEqual(session.activePage, page)
        XCTAssertEqual(session.state, .loading)
    }

    func testStashedRendererTerminationWaitsForNextShowToReloadWithScrollFallback() throws {
        var creationCount = 0
        var loadedURLs: [URL?] = []
        var appliedRestorations: [DurablePageRestoration] = []
        let session = NotionWebSession(
            loadRequest: { _, request in loadedURLs.append(request.url) },
            webViewFactory: {
                creationCount += 1
                return WKWebView()
            },
            scrollRestorer: { _, restoration in appliedRestorations.append(restoration) },
            scheduleHiddenIdleEviction: { _, _ in AnyCancellable {} }
        )
        let page = try makePage(id: firstPageID, title: "Roadmap")
        session.activate(page: page)
        let liveWebView = try XCTUnwrap(session.webView)
        session.webView(liveWebView, didFinish: nil)
        session.handleScrollSnapshot(NotionScrollSnapshot(x: 0, y: 640, progress: 0.5))
        session.panelDidHide()

        session.webViewWebContentProcessDidTerminate(liveWebView)

        XCTAssertTrue(session.webView === liveWebView)
        XCTAssertEqual(session.state, .suspended)
        XCTAssertEqual(creationCount, 1)
        XCTAssertEqual(loadedURLs, [page.canonicalURL])
        XCTAssertNil(session.captureActivePageRestoration())

        session.panelDidShow()

        XCTAssertTrue(session.webView === liveWebView)
        XCTAssertEqual(session.state, .loading)
        XCTAssertEqual(creationCount, 1)
        XCTAssertEqual(loadedURLs, [page.canonicalURL, page.canonicalURL])

        session.webView(liveWebView, didFinish: nil)

        XCTAssertEqual(session.state, .active)
        XCTAssertEqual(appliedRestorations.map(\.scrollY), [640])
        XCTAssertEqual(appliedRestorations.map(\.pageID), [page.pageID])
    }

    func testDeferredRendererReloadStillStopsAfterOneAutomaticAttempt() throws {
        var loadedURLs: [URL?] = []
        let session = NotionWebSession(
            loadRequest: { _, request in loadedURLs.append(request.url) },
            scheduleHiddenIdleEviction: { _, _ in AnyCancellable {} }
        )
        let page = try makePage(id: firstPageID, title: "Roadmap")
        session.activate(page: page)
        let webView = try XCTUnwrap(session.webView)
        session.webView(webView, didFinish: nil)
        session.panelDidHide()

        session.webViewWebContentProcessDidTerminate(webView)
        session.panelDidShow()
        session.webViewWebContentProcessDidTerminate(webView)

        XCTAssertEqual(loadedURLs, [page.canonicalURL, page.canonicalURL])
        guard case .failed = session.state else {
            return XCTFail("Expected a second termination to stop automatic reloads")
        }
    }

    func testSwitchingPagesAfterStashedTerminationLoadsOnlyTheNewPage() throws {
        var loadedURLs: [URL?] = []
        let session = NotionWebSession(
            loadRequest: { _, request in loadedURLs.append(request.url) },
            scheduleHiddenIdleEviction: { _, _ in AnyCancellable {} }
        )
        let firstPage = try makePage(id: firstPageID, title: "Roadmap")
        let secondPage = try makePage(id: secondPageID, title: "Notes")
        session.activate(page: firstPage)
        let webView = try XCTUnwrap(session.webView)
        session.webView(webView, didFinish: nil)
        session.panelDidHide()
        session.webViewWebContentProcessDidTerminate(webView)

        session.activate(page: secondPage)
        session.panelDidShow()

        XCTAssertEqual(loadedURLs, [firstPage.canonicalURL, secondPage.canonicalURL])
        XCTAssertEqual(session.activePage, secondPage)
        XCTAssertEqual(session.state, .loading)
    }

    func testHiddenPanelEvictsItsWebViewAfterTheIdleTimer() throws {
        var scheduledIntervals: [TimeInterval] = []
        var scheduledActions: [@MainActor () -> Void] = []
        var stoppedWebViews: [WKWebView] = []
        let session = NotionWebSession(
            loadRequest: { _, _ in },
            stopLoading: { stoppedWebViews.append($0) },
            scheduleHiddenIdleEviction: { interval, action in
                scheduledIntervals.append(interval)
                scheduledActions.append(action)
                return AnyCancellable {}
            }
        )
        let page = try makePage(id: firstPageID, title: "Roadmap")
        session.activate(page: page)
        let webView = try XCTUnwrap(session.webView)
        session.webView(webView, didFinish: nil)

        session.panelDidHide()

        XCTAssertEqual(scheduledIntervals, [NotionWebSession.hiddenIdleEvictionDelay])
        XCTAssertEqual(NotionWebSession.hiddenIdleEvictionDelay, 4 * 60 * 60)
        XCTAssertTrue(session.webView === webView)

        try XCTUnwrap(scheduledActions.last)()

        XCTAssertNil(session.webView)
        XCTAssertEqual(session.state, .unloaded)
        XCTAssertEqual(session.webViewRetention, .evicted)
        XCTAssertEqual(stoppedWebViews, [webView])
    }

    func testShowingPanelCancelsTheHiddenIdleTimer() throws {
        var scheduledActions: [@MainActor () -> Void] = []
        var cancellationCount = 0
        let session = NotionWebSession(
            loadRequest: { _, _ in },
            scheduleHiddenIdleEviction: { _, action in
                scheduledActions.append(action)
                return AnyCancellable { cancellationCount += 1 }
            }
        )
        let page = try makePage(id: firstPageID, title: "Roadmap")
        session.activate(page: page)
        let webView = try XCTUnwrap(session.webView)
        session.webView(webView, didFinish: nil)
        session.panelDidHide()

        session.panelDidShow()

        XCTAssertEqual(cancellationCount, 1)
        try XCTUnwrap(scheduledActions.last)()
        XCTAssertTrue(session.webView === webView)
        XCTAssertEqual(session.state, .active)
    }

    func testIdleEvictionBelongsOnlyToTheCurrentStash() throws {
        var actions: [@MainActor () -> Void] = []
        let session = NotionWebSession(
            loadRequest: { _, _ in },
            scheduleHiddenIdleEviction: { _, action in
                actions.append(action)
                return AnyCancellable {}
            }
        )
        session.panelDidHide()
        XCTAssertTrue(actions.isEmpty)
        session.panelDidShow()
        session.activate(page: try makePage(id: firstPageID, title: "Roadmap"))
        let view = try XCTUnwrap(session.webView)
        session.webView(view, didFinish: nil)
        session.panelDidHide()
        session.panelDidHide()
        XCTAssertEqual(actions.count, 1)
        let stale = try XCTUnwrap(actions.first)

        session.panelDidShow()
        session.panelDidHide()
        XCTAssertEqual(actions.count, 2)
        stale()
        XCTAssertTrue(session.webView === view)
        try XCTUnwrap(actions.last)()
        XCTAssertNil(session.webView)
    }

    func testPressureEvictionCancelsIdleDeadline() throws {
        var cancellations = 0
        let session = NotionWebSession(
            loadRequest: { _, _ in },
            scheduleHiddenIdleEviction: { _, _ in
                AnyCancellable { cancellations += 1 }
            }
        )
        session.activate(page: try makePage(id: firstPageID, title: "Roadmap"))
        session.panelDidHide()
        session.handleMemoryPressure(.critical)
        XCTAssertNil(session.webView)
        XCTAssertEqual(cancellations, 1)
    }

    func testHiddenIdleTimerWaitsWhileTypingProtectsThePage() throws {
        var scheduledActions: [@MainActor () -> Void] = []
        let session = NotionWebSession(
            loadRequest: { _, _ in },
            scheduleHiddenIdleEviction: { _, action in
                scheduledActions.append(action)
                return AnyCancellable {}
            }
        )
        let page = try makePage(id: firstPageID, title: "Roadmap")
        session.activate(page: page)
        let webView = try XCTUnwrap(session.webView)
        session.webView(webView, didFinish: nil)
        session.panelDidHide()
        session.handleEditorActivity(.typingStarted)

        try XCTUnwrap(scheduledActions.last)()

        XCTAssertTrue(session.webView === webView)
        XCTAssertEqual(scheduledActions.count, 2)

        session.handleEditorActivity(.editingEnded)
        try XCTUnwrap(scheduledActions.last)()

        XCTAssertNil(session.webView)
        XCTAssertEqual(session.state, .unloaded)
    }

    func testColdWakeSnapshotDisplaysUntilUsefulContentAndPrewarmWarmsEvictedSession() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: tempDir)
        }
        let store = NotionPageSnapshotStore(directoryURL: tempDir)
        let snapshot = NSImage(size: NSSize(width: 200, height: 120))
        snapshot.lockFocus()
        NSColor.systemBlue.setFill()
        NSRect(x: 0, y: 0, width: 200, height: 120).fill()
        snapshot.unlockFocus()

        let page = try makePage(id: firstPageID, title: "Roadmap")
        store.store(snapshot, for: page.pageID)

        let documentID = UUID()
        var loadedCount = 0
        var fallbackActions: [@MainActor () -> Void] = []
        let session = NotionWebSession(
            loadRequest: { _, _ in loadedCount += 1 },
            webViewFactory: { TrustedURLWebView(url: page.canonicalURL) },
            interactionStateReader: { _ in nil },
            selectionEvaluator: { _, _, completion in
                completion(.success(NSNull()))
            },
            usefulContentDocumentIdentifierReader: { _, completion in
                completion(documentID)
            },
            scheduleHiddenIdleEviction: { _, _ in AnyCancellable {} },
            scheduleHiddenMemoryCheck: { _, _ in AnyCancellable {} },
            snapshotStore: store,
            scheduleColdWakeSnapshotFallback: { _, action in
                fallbackActions.append(action)
                return AnyCancellable {}
            }
        )
        session.activate(page: page)
        session.panelDidHide()
        session.evictWarmWebView()
        XCTAssertNil(session.webView)

        // Pre-warming while hidden should not attach a visible snapshot overlay yet.
        session.prewarmIfEvicted()
        XCTAssertNotNil(session.webView)
        XCTAssertEqual(loadedCount, 2)
        XCTAssertEqual(session.state, .suspended)
        XCTAssertNil(session.coldWakeSnapshotImage)

        // Showing while a pre-warmed load is still in flight surfaces the snapshot
        // lazily and keeps it across didFinish until useful-content reports ready.
        session.panelDidShow()
        XCTAssertEqual(session.state, .loading)
        XCTAssertNotNil(session.coldWakeSnapshotImage)

        let webView = try XCTUnwrap(session.webView)
        session.webView(webView, didFinish: nil)
        XCTAssertNotNil(session.coldWakeSnapshotImage)
        XCTAssertEqual(fallbackActions.count, 1)

        // Generation 1 (initial activate) -> 2 (evict remove) -> 3 (prewarm install).
        session.handleUsefulContent(
            NotionUsefulContentMessage(state: .ready, documentID: documentID),
            from: webView,
            generation: 3
        )
        XCTAssertNil(session.coldWakeSnapshotImage)

        // If useful-content never fires after didFinish on a cold wake, the fallback
        // timer clears the snapshot mask.
        session.panelDidHide()
        session.evictWarmWebView()
        XCTAssertNil(session.webView)
        session.panelDidShow()
        XCTAssertNotNil(session.coldWakeSnapshotImage)
        let secondWebView = try XCTUnwrap(session.webView)
        session.webView(secondWebView, didFinish: nil)
        XCTAssertNotNil(session.coldWakeSnapshotImage)
        try XCTUnwrap(fallbackActions.last)()
        XCTAssertNil(session.coldWakeSnapshotImage)
    }

    func testColdWakeSnapshotClearsOnEvictionCustomURLFinishAndDisplaysOnRendererRecovery() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: tempDir)
        }
        let store = NotionPageSnapshotStore(directoryURL: tempDir)
        let snapshot = NSImage(size: NSSize(width: 120, height: 80))
        snapshot.lockFocus()
        NSColor.systemOrange.setFill()
        NSRect(x: 0, y: 0, width: 120, height: 80).fill()
        snapshot.unlockFocus()

        let page = try makePage(id: firstPageID, title: "Roadmap")
        let customPin = try CustomPinnedURL(validatingString: "https://canvas.example.edu/courses/1")
        store.store(snapshot, for: page.pageID)
        store.store(snapshot, for: customPin.id)

        let session = NotionWebSession(
            loadRequest: { _, _ in },
            webViewFactory: { TrustedURLWebView(url: page.canonicalURL) },
            scheduleHiddenIdleEviction: { _, _ in AnyCancellable {} },
            scheduleHiddenMemoryCheck: { _, _ in AnyCancellable {} },
            snapshotStore: store
        )

        // Renderer termination displays the cached snapshot while recovering.
        session.activate(page: page)
        let webView = try XCTUnwrap(session.webView)
        session.webViewWebContentProcessDidTerminate(webView)
        XCTAssertNotNil(session.coldWakeSnapshotImage)

        // Hiding and evicting clears the snapshot so it cannot stick when unloaded.
        session.panelDidHide()
        XCTAssertNil(session.coldWakeSnapshotImage)
        session.evictWarmWebView()
        XCTAssertNil(session.coldWakeSnapshotImage)

        // Custom pinned URLs clear their cold-wake snapshot immediately on didFinish.
        session.panelDidShow()
        session.activate(customURL: customPin)
        session.panelDidHide()
        session.evictWarmWebView()
        session.panelDidShow()
        XCTAssertNotNil(session.coldWakeSnapshotImage)
        session.webView(try XCTUnwrap(session.webView), didFinish: nil)
        XCTAssertNil(session.coldWakeSnapshotImage)
    }

    func testMemoryFootprintReaderEvictsStashedWebViewWhenOverHighWater() throws {
        @MainActor
        final class FootprintState {
            var bytes: UInt64 = 500 * 1024 * 1024
        }
        var memoryChecks: [@MainActor () -> Void] = []
        let footprintState = FootprintState()
        let session = NotionWebSession(
            loadRequest: { _, _ in },
            scheduleHiddenIdleEviction: { _, _ in AnyCancellable {} },
            hiddenMemoryCheckInterval: 900,
            hiddenMemoryHighWaterBytes: 900 * 1024 * 1024,
            scheduleHiddenMemoryCheck: { _, action in
                memoryChecks.append(action)
                return AnyCancellable {}
            },
            webContentFootprintReader: { _ in footprintState.bytes }
        )
        let page = try makePage(id: firstPageID, title: "Roadmap")
        session.activate(page: page)
        session.panelDidHide()

        XCTAssertEqual(memoryChecks.count, 1)
        try XCTUnwrap(memoryChecks.last)()
        XCTAssertNotNil(session.webView)
        XCTAssertEqual(memoryChecks.count, 2)

        footprintState.bytes = 950 * 1024 * 1024
        try XCTUnwrap(memoryChecks.last)()
        XCTAssertNil(session.webView)
        XCTAssertEqual(session.state, .unloaded)
    }

    func testCaptureActivePageSnapshotForTerminationPersistsAndBoundsStalledCapturer() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: tempDir)
        }
        let store = NotionPageSnapshotStore(directoryURL: tempDir)
        let page = try makePage(id: firstPageID, title: "Roadmap")
        let captured = NSImage(size: NSSize(width: 80, height: 60))
        captured.lockFocus()
        NSColor.systemGreen.setFill()
        NSRect(x: 0, y: 0, width: 80, height: 60).fill()
        captured.unlockFocus()

        let session = NotionWebSession(
            loadRequest: { _, _ in },
            webViewFactory: { TrustedURLWebView(url: page.canonicalURL) },
            snapshotStore: store,
            snapshotCapturer: { _, completion in
                completion(captured)
            }
        )
        session.activate(page: page)
        session.webView(try XCTUnwrap(session.webView), didFinish: nil)

        await session.captureActivePageSnapshotForTermination(timeout: .milliseconds(250))

        let fileURL = try XCTUnwrap(store.fileURL(for: page.pageID))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))

        // A stalled capturer must not block termination past the timeout.
        let stalledSession = NotionWebSession(
            loadRequest: { _, _ in },
            webViewFactory: { TrustedURLWebView(url: page.canonicalURL) },
            snapshotStore: store,
            snapshotCapturer: { _, _ in }
        )
        stalledSession.activate(page: page)
        stalledSession.webView(try XCTUnwrap(stalledSession.webView), didFinish: nil)
        await stalledSession.captureActivePageSnapshotForTermination(timeout: .milliseconds(40))
    }

    func testActivePageRestorationCapturesLatestScrollForTermination() throws {
        let page = try makePage(id: firstPageID, title: "Roadmap")
        let webView = TrustedURLWebView(url: page.canonicalURL)
        let session = NotionWebSession(webView: webView, loadRequest: { _, _ in })
        session.activate(page: page)
        session.handleScrollSnapshot(NotionScrollSnapshot(x: 0, y: 900, progress: 0.6))

        let restoration = try XCTUnwrap(session.captureActivePageRestoration())

        XCTAssertEqual(restoration.pageID, page.pageID)
        XCTAssertEqual(restoration.lastURL, page.canonicalURL)
        XCTAssertEqual(restoration.scrollY, 900)
        XCTAssertEqual(restoration.scrollProgress, 0.6)

        let pin = try CustomPinnedURL(validatingString: "https://canvas.example.edu/courses/12")
        session.activate(customURL: pin)
        XCTAssertNil(session.captureActivePageRestoration())
    }

    func testFailedAutomaticRecoverySurfacesRetryableNativeFailure() throws {
        var loadedURLs: [URL?] = []
        let session = NotionWebSession(
            loadRequest: { _, request in loadedURLs.append(request.url) }
        )
        let page = try makePage(id: firstPageID, title: "Roadmap")
        session.activate(page: page)
        let webView = try XCTUnwrap(session.webView)
        session.webViewWebContentProcessDidTerminate(webView)

        session.webView(
            webView,
            didFailProvisionalNavigation: nil,
            withError: NSError(domain: "Test", code: 1)
        )
        session.webView(webView, didFinish: nil)

        guard case .failed = session.state else {
            return XCTFail("Expected a retryable native failure state")
        }
        let chrome = PiPChromeView(webSession: session)
        XCTAssertTrue(String(reflecting: chrome.body).contains("Try Again"))

        session.reloadPinnedPage(page)

        XCTAssertEqual(loadedURLs, [page.canonicalURL, page.canonicalURL, page.canonicalURL])
        XCTAssertEqual(session.state, .loading)
    }

    func testRepeatedTerminationStopsAfterOneAutomaticReload() throws {
        var loadedURLs: [URL?] = []
        let session = NotionWebSession(
            loadRequest: { _, request in loadedURLs.append(request.url) }
        )
        let page = try makePage(id: firstPageID, title: "Roadmap")
        session.activate(page: page)
        let webView = try XCTUnwrap(session.webView)

        session.webViewWebContentProcessDidTerminate(webView)
        session.webViewWebContentProcessDidTerminate(webView)
        session.webViewWebContentProcessDidTerminate(webView)
        session.webView(webView, didStartProvisionalNavigation: nil)
        session.webView(webView, didFinish: nil)

        XCTAssertEqual(loadedURLs, [page.canonicalURL, page.canonicalURL])
        XCTAssertTrue(session.webView === webView)
        guard case .failed = session.state else {
            return XCTFail("Expected repeated termination to stop automatic reloads")
        }
    }

    func testCustomPinnedURLGetsOneAutomaticReloadAfterRendererTermination() throws {
        var loadedURLs: [URL?] = []
        let session = NotionWebSession(
            loadRequest: { _, request in loadedURLs.append(request.url) }
        )
        let pin = try CustomPinnedURL(validatingString: "https://canvas.example.edu/courses/12")
        session.activate(customURL: pin)
        let webView = try XCTUnwrap(session.webView)

        session.webViewWebContentProcessDidTerminate(webView)

        XCTAssertEqual(loadedURLs, [pin.canonicalURL, pin.canonicalURL])
        XCTAssertEqual(session.state, .loading)
        XCTAssertEqual(session.activeCustomURL, pin)

        session.webViewWebContentProcessDidTerminate(webView)

        XCTAssertEqual(loadedURLs, [pin.canonicalURL, pin.canonicalURL])
        guard case let .failed(message) = session.state else {
            return XCTFail("Expected a second termination to stop automatic reloads")
        }
        XCTAssertEqual(
            message,
            NotionWebSession.rendererRecoveryFailureMessage(isCustomURL: true)
        )
    }

    func testSuccessfulRecoveryRestoresSamePageScrollButNeverDOMSelection() throws {
        let page = try makePage(id: firstPageID, title: "Roadmap")
        let webView = TrustedURLWebView(url: page.canonicalURL)
        var appliedRestorations: [DurablePageRestoration] = []
        var insertionEvaluationCount = 0
        let session = NotionWebSession(
            webView: webView,
            loadRequest: { _, _ in },
            scrollRestorer: { _, restoration in
                appliedRestorations.append(restoration)
            },
            selectionEvaluator: { _, evaluation, completion in
                switch evaluation {
                case .capture:
                    completion(.success(self.validSelectionSnapshotValue()))
                case .restore:
                    XCTFail("Terminated DOM selection must never be restored")
                    completion(.success(false))
                case .insert:
                    insertionEvaluationCount += 1
                    completion(.success(self.validSelectionSnapshotValue()))
                case .pasteMarkdown:
                    insertionEvaluationCount += 1
                    completion(.success(self.validSelectionSnapshotValue()))
                case .appendMarkdownToPage:
                    insertionEvaluationCount += 1
                    completion(.success(true))
                }
            }
        )
        session.activate(page: page)
        var remembered = false
        session.rememberCurrentEditorCursor { remembered = $0 }
        session.handleScrollSnapshot(NotionScrollSnapshot(x: 8, y: 480, progress: 0.4))

        session.webViewWebContentProcessDidTerminate(webView)
        var insertionSucceeded = true
        session.insertAtSavedEditorCursor("unsafe") { insertionSucceeded = $0 }
        session.webView(webView, didFinish: nil)

        XCTAssertTrue(remembered)
        XCTAssertFalse(insertionSucceeded)
        XCTAssertEqual(insertionEvaluationCount, 0)
        let restoration = try XCTUnwrap(appliedRestorations.first)
        XCTAssertEqual(appliedRestorations.count, 1)
        XCTAssertEqual(restoration.pageID, page.pageID)
        XCTAssertEqual(restoration.lastURL, page.canonicalURL)
        XCTAssertEqual(restoration.scrollX, 8)
        XCTAssertEqual(restoration.scrollY, 480)
        XCTAssertEqual(restoration.scrollProgress, 0.4)
    }

    func testRecoveryCompletesAfterValidatedRedirectWithoutRestoringOldPageScroll() throws {
        let firstPage = try makePage(id: firstPageID, title: "Roadmap")
        let secondPage = try makePage(id: secondPageID, title: "Notes")
        let webView = WKWebView()
        var appliedRestorations: [DurablePageRestoration] = []
        let session = NotionWebSession(
            webView: webView,
            loadRequest: { webView, request in webView.load(request) },
            scrollRestorer: { _, restoration in
                appliedRestorations.append(restoration)
            }
        )
        session.onPageResolved = { _ in }
        session.activate(page: firstPage)
        session.handleScrollSnapshot(NotionScrollSnapshot(x: 8, y: 480, progress: 0.4))
        session.webViewWebContentProcessDidTerminate(webView)

        webView.load(URLRequest(url: secondPage.canonicalURL))
        session.webView(webView, didFinish: nil)

        XCTAssertTrue(session.webView === webView)
        XCTAssertEqual(session.activePage, secondPage)
        XCTAssertEqual(session.state, .active)
        XCTAssertTrue(appliedRestorations.isEmpty)
    }

    func testTerminationDuringPageSwitchCannotLetStaleCallbacksReplaceSelection() throws {
        var loads: [(WKWebView, URL?)] = []
        var interactionReadCount = 0
        var capturedRestorations: [DurablePageRestoration] = []
        let session = NotionWebSession(
            loadRequest: { webView, request in loads.append((webView, request.url)) },
            interactionStateReader: { _ in
                interactionReadCount += 1
                return "must-not-survive-termination"
            }
        )
        session.onRestorationCaptured = { capturedRestorations.append($0) }
        let firstPage = try makePage(id: firstPageID, title: "Roadmap")
        let secondPage = try makePage(id: secondPageID, title: "Notes")
        session.activate(page: firstPage)
        let staleWebView = try XCTUnwrap(session.webView)
        session.webViewWebContentProcessDidTerminate(staleWebView)
        session.activate(page: secondPage)
        let currentWebView = try XCTUnwrap(session.webView)
        XCTAssertFalse(currentWebView === staleWebView)

        session.webView(staleWebView, didStartProvisionalNavigation: nil)
        session.webView(
            staleWebView,
            didFailProvisionalNavigation: nil,
            withError: NSError(
                domain: "Test",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Stale provisional failure"]
            )
        )
        session.webView(
            staleWebView,
            didFail: nil,
            withError: NSError(
                domain: "Test",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Stale committed failure"]
            )
        )
        session.webView(staleWebView, didFinish: nil)
        session.webViewWebContentProcessDidTerminate(staleWebView)
        session.adoptResolvedPage(at: firstPage.canonicalURL, from: staleWebView)
        session.handleEditorActivity(.typingStarted, from: staleWebView)

        XCTAssertEqual(session.state, .loading)
        XCTAssertEqual(session.activePage, secondPage)
        XCTAssertFalse(session.isTypingInPage)
        XCTAssertEqual(interactionReadCount, 0)
        XCTAssertTrue(capturedRestorations.isEmpty)
        XCTAssertEqual(loads.map(\.1), [
            firstPage.canonicalURL,
            firstPage.canonicalURL,
            secondPage.canonicalURL,
        ])
    }

    func testRendererTerminationRefreshesBridgeAndObservationGeneration() throws {
        var bridgeRemovalCount = 0
        var observationInvalidationCount = 0
        let session = NotionWebSession(
            loadRequest: { _, _ in },
            invalidateURLObservation: { observation in
                observationInvalidationCount += 1
                observation.invalidate()
            },
            removeActivityBridge: { controller in
                bridgeRemovalCount += 1
                NotionWebScriptMessageCoordinator.removeAllBridges(from: controller)
            }
        )
        try session.activate(page: makePage(id: firstPageID, title: "Roadmap"))
        let retiredWebView = try XCTUnwrap(session.webView)

        session.webViewWebContentProcessDidTerminate(retiredWebView)
        session.webViewWebContentProcessDidTerminate(retiredWebView)

        XCTAssertEqual(bridgeRemovalCount, 2)
        XCTAssertEqual(observationInvalidationCount, 2)
        XCTAssertTrue(session.webView === retiredWebView)
    }

    func testMemoryPressureWarningRespectsTypingButCriticalPressureDoesNot() throws {
        var stoppedWebViews: [WKWebView] = []
        let session = NotionWebSession(
            loadRequest: { _, _ in },
            stopLoading: { stoppedWebViews.append($0) }
        )
        try session.activate(page: makePage(id: firstPageID, title: "Roadmap"))
        let webView = try XCTUnwrap(session.webView)

        session.handleMemoryPressure(.critical)
        XCTAssertTrue(session.webView === webView)

        session.panelDidHide()
        session.handleEditorActivity(.typingStarted)
        session.handleMemoryPressure(.warning)
        XCTAssertTrue(session.webView === webView)

        session.handleMemoryPressure(.critical)
        XCTAssertNil(session.webView)
        XCTAssertEqual(stoppedWebViews, [webView])
    }

    func testMemoryPressureWarningEvictsOnlyAHiddenPanelAndKeepsInteractionState() throws {
        var restoredStates: [String] = []
        let session = NotionWebSession(
            loadRequest: { _, _ in },
            interactionStateReader: { _ in "saved-interaction" },
            interactionStateWriter: { _, state in
                if let state = state as? String {
                    restoredStates.append(state)
                }
            },
            scheduleHiddenIdleEviction: { _, _ in AnyCancellable {} }
        )
        let page = try makePage(id: firstPageID, title: "Roadmap")
        session.activate(page: page)
        let webView = try XCTUnwrap(session.webView)
        session.webView(webView, didFinish: nil)

        session.handleMemoryPressure(.warning)
        XCTAssertTrue(session.webView === webView)
        XCTAssertEqual(session.state, .active)

        session.panelDidHide()
        session.handleMemoryPressure(.warning)

        XCTAssertNil(session.webView)
        XCTAssertEqual(session.state, .unloaded)

        session.panelDidShow()

        XCTAssertEqual(restoredStates, ["saved-interaction"])
    }

    func testCriticalMemoryPressureDoesNotWaitForPendingSelectionCapture() throws {
        var captureCompletion: NotionEditorSelectionEvaluationCompletion?
        let page = try makePage(id: firstPageID, title: "Roadmap")
        let webView = TrustedURLWebView(url: page.canonicalURL)
        let session = NotionWebSession(
            webView: webView,
            loadRequest: { _, _ in },
            selectionEvaluator: { _, evaluation, completion in
                if case .capture = evaluation {
                    captureCompletion = completion
                }
            }
        )
        session.activate(page: page)
        session.webView(webView, didFinish: nil)

        session.panelDidHide()
        XCTAssertNotNil(captureCompletion)
        XCTAssertEqual(session.state, .active)

        session.handleMemoryPressure(.critical)

        XCTAssertNil(session.webView)
        XCTAssertEqual(session.state, .unloaded)
    }

    func testShowingPanelAfterEvictionRecreatesAndRestoresInteractionState() throws {
        var requests: [URLRequest] = []
        var restoredStates: [String] = []
        var creationCount = 0
        let session = NotionWebSession(
            loadRequest: { _, request in requests.append(request) },
            webViewFactory: {
                creationCount += 1
                return WKWebView()
            },
            interactionStateReader: { _ in "saved-interaction" },
            interactionStateWriter: { _, state in
                if let state = state as? String {
                    restoredStates.append(state)
                }
            }
        )
        let page = try makePage(id: firstPageID, title: "Roadmap")
        session.activate(page: page)
        session.panelDidHide()
        session.evictWarmWebView()
        session.panelDidShow()
        session.panelDidShow()

        XCTAssertEqual(creationCount, 2)
        XCTAssertEqual(restoredStates, ["saved-interaction"])
        XCTAssertEqual(requests.map(\.url), [page.canonicalURL])
        XCTAssertEqual(session.state, .loading)
    }

    func testRestoredInteractionStateIsReleasedAfterApplyingToReplacementWebView() throws {
        weak var restoredState: InteractionStateSentinel?
        let session = NotionWebSession(
            loadRequest: { _, _ in },
            interactionStateReader: { _ in
                let state = InteractionStateSentinel()
                restoredState = state
                return state
            },
            interactionStateWriter: { _, _ in }
        )
        let page = try makePage(id: firstPageID, title: "Roadmap")

        session.activate(page: page)
        session.panelDidHide()
        session.evictWarmWebView()
        XCTAssertNotNil(restoredState)

        session.panelDidShow()

        XCTAssertNil(restoredState)
    }

    func testChangingSelectedPageWhileSuspendedDiscardsStaleStateAndLoadsNewPage() throws {
        var requests: [URLRequest] = []
        var restoredStateCount = 0
        let session = NotionWebSession(
            loadRequest: { _, request in requests.append(request) },
            interactionStateReader: { _ in "stale-interaction" },
            interactionStateWriter: { _, _ in restoredStateCount += 1 }
        )
        let firstPage = try makePage(id: firstPageID, title: "Roadmap")
        let secondPage = try makePage(id: secondPageID, title: "Notes")
        session.activate(page: firstPage)
        session.panelDidHide()

        session.activate(page: secondPage)
        session.evictWarmWebView()
        session.panelDidShow()

        XCTAssertEqual(requests.map(\.url), [firstPage.canonicalURL, secondPage.canonicalURL])
        XCTAssertEqual(restoredStateCount, 0)
        XCTAssertEqual(session.activePage, secondPage)
    }

    func testEvictionAfterSuspendedPageChangeDoesNotRestoreOldWebViewURL() throws {
        var requests: [URLRequest] = []
        let firstPage = try makePage(id: firstPageID, title: "Roadmap")
        let secondPage = try makePage(id: secondPageID, title: "Notes")
        let oldWebView = WKWebView()
        oldWebView.load(URLRequest(url: firstPage.canonicalURL))
        XCTAssertEqual(oldWebView.url, firstPage.canonicalURL)
        let session = NotionWebSession(
            webView: oldWebView,
            loadRequest: { _, request in requests.append(request) },
            interactionStateReader: { _ in nil }
        )
        session.activate(page: firstPage)
        session.panelDidHide()

        session.activate(page: secondPage)
        session.evictWarmWebView()
        session.panelDidShow()

        XCTAssertEqual(requests.map(\.url), [firstPage.canonicalURL, secondPage.canonicalURL])
    }

    func testLateOldPageResolutionCannotReplaceNewSelectionWhileSuspended() throws {
        var resolvedPages: [NotionPageReference] = []
        let session = NotionWebSession(loadRequest: { _, _ in })
        let firstPage = try makePage(id: firstPageID, title: "Roadmap")
        let secondPage = try makePage(id: secondPageID, title: "Notes")
        session.onPageResolved = { resolvedPages.append($0) }
        session.activate(page: firstPage)
        session.panelDidHide()
        session.activate(page: secondPage)

        session.adoptResolvedPage(at: firstPage.canonicalURL)

        XCTAssertEqual(session.activePage, secondPage)
        XCTAssertTrue(resolvedPages.isEmpty)
    }

    func testPostResumeStaleCandidateCannotReplaceReusedWebViewURL() throws {
        var resolvedPages: [NotionPageReference] = []
        let webView = WKWebView()
        let session = NotionWebSession(
            webView: webView,
            loadRequest: { webView, request in webView.load(request) }
        )
        let firstPage = try makePage(id: firstPageID, title: "Roadmap")
        let secondPage = try makePage(id: secondPageID, title: "Notes")
        session.onPageResolved = { resolvedPages.append($0) }
        session.activate(page: firstPage)
        session.panelDidHide()
        session.activate(page: secondPage)

        session.panelDidShow()
        let reusedWebView = try XCTUnwrap(session.webView)
        XCTAssertIdentical(reusedWebView, webView)
        XCTAssertEqual(reusedWebView.url, secondPage.canonicalURL)
        session.adoptResolvedPage(at: firstPage.canonicalURL)

        XCTAssertEqual(session.activePage, secondPage)
        XCTAssertTrue(resolvedPages.isEmpty)
    }

    func testEvictionWithoutInteractionStateReloadsSavedCanonicalURL() throws {
        var requests: [URLRequest] = []
        let session = NotionWebSession(
            loadRequest: { _, request in requests.append(request) },
            interactionStateReader: { _ in nil }
        )
        let page = try makePage(id: firstPageID, title: "Roadmap")
        session.activate(page: page)
        session.panelDidHide()
        session.evictWarmWebView()
        session.panelDidShow()

        XCTAssertEqual(requests.map(\.url), [page.canonicalURL, page.canonicalURL])
    }

    func testLifecyclePublishesUnloadedLoadingActiveSuspendedUnloaded() throws {
        let session = NotionWebSession(loadRequest: { _, _ in })
        let page = try makePage(id: firstPageID, title: "Roadmap")
        XCTAssertEqual(session.state, .unloaded)

        session.activate(page: page)
        XCTAssertEqual(session.state, .loading)

        let navigationDelegate = try XCTUnwrap(session as WKNavigationDelegate)
        try navigationDelegate.webView?(XCTUnwrap(session.webView), didFinish: nil)
        XCTAssertEqual(session.state, .active)

        session.panelDidHide()
        XCTAssertEqual(session.state, .suspended)

        session.evictWarmWebView()
        XCTAssertEqual(session.state, .unloaded)
    }

    func testPanelVisibilityChangesPublishWhileSessionRemainsUnloaded() {
        let session = NotionWebSession()
        var publicationCount = 0
        let observation = session.objectWillChange.sink {
            publicationCount += 1
        }

        session.panelDidHide()
        session.panelDidShow()

        XCTAssertEqual(session.state, .unloaded)
        XCTAssertNil(session.webView)
        XCTAssertEqual(publicationCount, 2)
        withExtendedLifetime(observation) {}
    }

    func testShowingPanelResumesWarmLiveWebViewWithoutReloading() throws {
        var requests: [URLRequest] = []
        let session = NotionWebSession(
            loadRequest: { _, request in requests.append(request) }
        )
        let page = try makePage(id: firstPageID, title: "Roadmap")
        session.activate(page: page)
        let webView = try XCTUnwrap(session.webView)
        let navigationDelegate = try XCTUnwrap(session as WKNavigationDelegate)
        navigationDelegate.webView?(webView, didFinish: nil)
        session.panelDidHide()

        session.panelDidShow()

        XCTAssertTrue(session.webView === webView)
        XCTAssertEqual(session.state, .active)
        XCTAssertEqual(requests.map(\.url), [page.canonicalURL])
    }

    func testLiveWebViewHostingRemainsMountedWhileSuspendedAndStopsAfterEviction() throws {
        let session = NotionWebSession(loadRequest: { _, _ in })
        try session.activate(page: makePage(id: firstPageID, title: "Roadmap"))
        let chrome = PiPChromeView(webSession: session)
        XCTAssertTrue(session.shouldHostWebView)
        XCTAssertTrue(PiPChromeView.shouldHostNotionWebView(for: session))

        session.panelDidHide()

        XCTAssertTrue(session.shouldHostWebView)
        XCTAssertTrue(PiPChromeView.shouldHostNotionWebView(for: session))
        session.evictWarmWebView()
        XCTAssertFalse(session.shouldHostWebView)
        XCTAssertFalse(PiPChromeView.shouldHostNotionWebView(for: session))

        session.panelDidShow()
        XCTAssertTrue(session.shouldHostWebView)
        XCTAssertTrue(PiPChromeView.shouldHostNotionWebView(for: session))
        _ = chrome.body
    }

    func testHiddenNavigationStartRemainsSuspendedUntilCriticalPressureEvicts() throws {
        let session = NotionWebSession(loadRequest: { _, _ in })
        try session.activate(page: makePage(id: firstPageID, title: "Roadmap"))
        let webView = try XCTUnwrap(session.webView)
        let navigationDelegate = try XCTUnwrap(session as WKNavigationDelegate)
        session.panelDidHide()

        navigationDelegate.webView?(webView, didStartProvisionalNavigation: nil)

        XCTAssertEqual(session.state, .suspended)
        session.handleMemoryPressure(.critical)
        XCTAssertNil(session.webView)
    }

    func testHiddenNavigationFinishRemainsSuspendedUntilCriticalPressureEvicts() throws {
        let session = NotionWebSession(loadRequest: { _, _ in })
        try session.activate(page: makePage(id: firstPageID, title: "Roadmap"))
        let webView = try XCTUnwrap(session.webView)
        let navigationDelegate = try XCTUnwrap(session as WKNavigationDelegate)
        session.panelDidHide()

        navigationDelegate.webView?(webView, didFinish: nil)

        XCTAssertEqual(session.state, .suspended)
        session.handleMemoryPressure(.critical)
        XCTAssertNil(session.webView)
    }

    func testHiddenNavigationFailureRemainsSuspendedUntilCriticalPressureEvicts() throws {
        let session = NotionWebSession(loadRequest: { _, _ in })
        try session.activate(page: makePage(id: firstPageID, title: "Roadmap"))
        let webView = try XCTUnwrap(session.webView)
        let navigationDelegate = try XCTUnwrap(session as WKNavigationDelegate)
        session.panelDidHide()
        let error = NSError(
            domain: "Test",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Offline"]
        )

        navigationDelegate.webView?(webView, didFail: nil, withError: error)

        XCTAssertEqual(session.state, .suspended)
        session.handleMemoryPressure(.critical)
        XCTAssertNil(session.webView)
    }

    func testHiddenNavigationOutcomesBecomeVisibleOnlyAfterPanelResumes() throws {
        let session = NotionWebSession(loadRequest: { _, _ in })
        try session.activate(page: makePage(id: firstPageID, title: "Roadmap"))
        let webView = try XCTUnwrap(session.webView)
        let navigationDelegate = try XCTUnwrap(session as WKNavigationDelegate)

        session.panelDidHide()
        navigationDelegate.webView?(webView, didFinish: nil)
        XCTAssertEqual(session.state, .suspended)
        session.panelDidShow()
        XCTAssertEqual(session.state, .active)

        session.panelDidHide()
        navigationDelegate.webView?(
            webView,
            didFail: nil,
            withError: NSError(
                domain: "Test",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Offline"]
            )
        )
        XCTAssertEqual(session.state, .suspended)
        session.panelDidShow()
        XCTAssertEqual(session.state, .failed("Notion couldn't load this page."))

        session.panelDidHide()
        navigationDelegate.webView?(webView, didStartProvisionalNavigation: nil)
        XCTAssertEqual(session.state, .suspended)
        session.panelDidShow()
        XCTAssertEqual(session.state, .loading)
    }

    func testURLChangeReportsNewCanonicalPageOnceAcrossNavigationCompletion() throws {
        var resolvedPages: [NotionPageReference] = []
        let session = NotionWebSession()
        session.onPageResolved = { resolvedPages.append($0) }
        try session.activate(page: makePage(id: firstPageID, title: "Roadmap"))
        let webView = try XCTUnwrap(session.webView)
        try webView.load(
            URLRequest(
                url: XCTUnwrap(
                    URL(string: "https://www.notion.so/New-Page-\(secondPageID)?pvs=4")
                )
            )
        )
        let navigationDelegate = try XCTUnwrap(session as WKNavigationDelegate)

        XCTAssertEqual(resolvedPages.map(\.pageID), [secondPageID])
        XCTAssertEqual(session.activePage?.pageID, secondPageID)

        navigationDelegate.webView?(webView, didFinish: nil)
        navigationDelegate.webView?(webView, didFinish: nil)

        XCTAssertEqual(resolvedPages.map(\.pageID), [secondPageID])
        XCTAssertEqual(session.activePage?.pageID, secondPageID)
    }

    func testSamePageSlugResolutionPublishesRecoveredTitle() throws {
        var resolvedPages: [NotionPageReference] = []
        let session = NotionWebSession()
        session.onPageResolved = { resolvedPages.append($0) }
        let barePage = try NotionPageReference(
            validating: XCTUnwrap(URL(string: "https://www.notion.so/\(firstPageID)"))
        )
        session.activate(page: barePage)
        let webView = try XCTUnwrap(session.webView)

        try webView.load(
            URLRequest(
                url: XCTUnwrap(
                    URL(string: "https://www.notion.so/Project-Roadmap-\(firstPageID)?pvs=4")
                )
            )
        )

        XCTAssertEqual(resolvedPages.map(\.displayTitle), ["Project Roadmap"])
        XCTAssertEqual(session.activePage?.displayTitle, "Project Roadmap")
    }

    func testFinishedBarePagePublishesDocumentTitle() throws {
        let barePage = try NotionPageReference(
            validating: XCTUnwrap(URL(string: "https://www.notion.so/\(firstPageID)"))
        )
        let webView = TrustedURLWebView(
            url: barePage.canonicalURL,
            title: " Project Roadmap | Notion "
        )
        let session = NotionWebSession(
            webView: webView,
            loadRequest: { _, _ in }
        )
        var resolvedPages: [NotionPageReference] = []
        session.onPageResolved = { resolvedPages.append($0) }
        session.activate(page: barePage)

        session.webView(webView, didFinish: nil)

        XCTAssertEqual(resolvedPages.map(\.displayTitle), ["Project Roadmap"])
        XCTAssertEqual(session.activePage?.displayTitle, "Project Roadmap")
    }

    func testSamePageBareRouteDoesNotDiscardKnownTitle() throws {
        var resolvedPages: [NotionPageReference] = []
        let session = NotionWebSession()
        session.onPageResolved = { resolvedPages.append($0) }
        let namedPage = try makePage(id: firstPageID, title: "Project-Roadmap")
        session.activate(page: namedPage)
        let webView = try XCTUnwrap(session.webView)

        try webView.load(
            URLRequest(
                url: XCTUnwrap(URL(string: "https://www.notion.so/\(firstPageID)"))
            )
        )

        XCTAssertEqual(resolvedPages.map(\.displayTitle), ["Project Roadmap"])
        XCTAssertEqual(session.activePage?.displayTitle, "Project Roadmap")
    }

    func testBarePageTitleChangePublishesMetadataWithoutEndingEditorActivity() throws {
        let barePage = try NotionPageReference(
            validating: XCTUnwrap(URL(string: "https://www.notion.so/\(firstPageID)"))
        )
        let webView = TrustedURLWebView(url: barePage.canonicalURL)
        let session = NotionWebSession(
            webView: webView,
            loadRequest: { _, _ in }
        )
        var resolvedPages: [NotionPageReference] = []
        session.onPageResolved = { resolvedPages.append($0) }
        session.activate(page: barePage)
        session.handleEditorActivity(.typingStarted)

        webView.publishTitle("Project Roadmap | Notion")

        XCTAssertEqual(resolvedPages.map(\.displayTitle), ["Project Roadmap"])
        XCTAssertEqual(session.activePage?.displayTitle, "Project Roadmap")
        XCTAssertTrue(session.isTypingInPage)
    }

    func testAppHostSPAURLChangeAdoptsCanonicalPage() throws {
        var resolvedPages: [NotionPageReference] = []
        let session = NotionWebSession()
        session.onPageResolved = { resolvedPages.append($0) }
        try session.activate(page: makePage(id: firstPageID, title: "Roadmap"))
        let webView = try XCTUnwrap(session.webView)
        let resolvedURL = try XCTUnwrap(
            URL(string: "https://app.notion.com/New-Page-\(secondPageID)?pvs=4#focus")
        )

        webView.load(URLRequest(url: resolvedURL))

        XCTAssertEqual(resolvedPages.map(\.canonicalURL.absoluteString), [
            "https://app.notion.com/New-Page-\(secondPageID)",
        ])
        XCTAssertEqual(session.activePage?.pageID, secondPageID)
    }

    func testFinishedIntermediateNavigationDoesNotReplaceActivePage() throws {
        var resolvedPages: [NotionPageReference] = []
        let session = NotionWebSession()
        let original = try makePage(id: firstPageID, title: "Roadmap")
        session.onPageResolved = { resolvedPages.append($0) }
        session.activate(page: original)
        let webView = try XCTUnwrap(session.webView)
        try webView.load(
            URLRequest(url: XCTUnwrap(URL(string: "https://www.notion.so/")))
        )
        let navigationDelegate = try XCTUnwrap(session as WKNavigationDelegate)

        navigationDelegate.webView?(webView, didFinish: nil)

        XCTAssertTrue(resolvedPages.isEmpty)
        XCTAssertEqual(session.activePage, original)
    }

    func testEditorActivityBridgeAcceptsOnlyMainFrameNotionHTTPSMessages() {
        XCTAssertEqual(
            NotionEditorActivityBridge.activity(
                from: "typingStarted",
                isMainFrame: true,
                scheme: "https",
                host: "app.notion.com"
            ),
            .typingStarted
        )
        XCTAssertEqual(
            NotionEditorActivityBridge.activity(
                from: "typingStarted",
                isMainFrame: true,
                scheme: "https",
                host: "www.notion.com"
            ),
            .typingStarted
        )
        XCTAssertEqual(
            NotionEditorActivityBridge.activity(
                from: "editingEnded",
                isMainFrame: true,
                scheme: "https",
                host: "notion.com"
            ),
            .editingEnded
        )
        XCTAssertEqual(
            NotionEditorActivityBridge.activity(
                from: "editingEnded",
                isMainFrame: true,
                scheme: "https",
                host: "www.notion.so"
            ),
            .editingEnded
        )

        XCTAssertNil(
            NotionEditorActivityBridge.activity(
                from: "typingStarted",
                isMainFrame: false,
                scheme: "https",
                host: "www.notion.so"
            )
        )
        XCTAssertNil(
            NotionEditorActivityBridge.activity(
                from: "typingStarted",
                isMainFrame: true,
                scheme: "http",
                host: "www.notion.so"
            )
        )
        XCTAssertNil(
            NotionEditorActivityBridge.activity(
                from: "typingStarted",
                isMainFrame: true,
                scheme: "https",
                host: "notion.example"
            )
        )
        XCTAssertNil(
            NotionEditorActivityBridge.activity(
                from: ["activity": "typingStarted"],
                isMainFrame: true,
                scheme: "https",
                host: "www.notion.so"
            )
        )
    }

    func testPiPChromeDoesNotRepeatWindowBrandIconInsideContent() {
        let chrome = PiPChromeView(webSession: NotionWebSession())

        XCTAssertFalse(String(reflecting: chrome.body).contains("rectangle.on.rectangle"))
    }

    func testPiPChromeOmitsPageSurfaceControlsFromTopBar() {
        let chrome = PiPChromeView(webSession: NotionWebSession())

        XCTAssertFalse(String(reflecting: chrome.body).contains("Page surface"))
    }

    func testTopControlsAreHiddenUntilTopEdgeIsHovered() {
        XCTAssertFalse(
            PiPChromeView.shouldShowTopControls(
                isHoveringTopEdge: false,
                isVoiceOverEnabled: false,
                isSwitchControlEnabled: false,
                isFullKeyboardAccessEnabled: false
            )
        )
        XCTAssertTrue(
            PiPChromeView.shouldShowTopControls(
                isHoveringTopEdge: true,
                isVoiceOverEnabled: false,
                isSwitchControlEnabled: false,
                isFullKeyboardAccessEnabled: false
            )
        )
    }

    func testTopControlsNeverChangeWebViewLayoutHeight() {
        XCTAssertEqual(PiPChromeView.topControlsReservedHeight(isVisible: false), 0)
        XCTAssertEqual(PiPChromeView.topControlsReservedHeight(isVisible: true), 0)
    }

    func testAccessibilityFeaturesKeepTopControlsVisibleWithoutHover() {
        XCTAssertFalse(
            PiPChromeView.shouldShowTopControls(
                isHoveringTopEdge: false,
                isVoiceOverEnabled: false,
                isSwitchControlEnabled: false,
                isFullKeyboardAccessEnabled: false
            )
        )
        XCTAssertTrue(
            PiPChromeView.shouldShowTopControls(
                isHoveringTopEdge: false,
                isVoiceOverEnabled: true,
                isSwitchControlEnabled: false,
                isFullKeyboardAccessEnabled: false
            )
        )
        XCTAssertTrue(
            PiPChromeView.shouldShowTopControls(
                isHoveringTopEdge: false,
                isVoiceOverEnabled: false,
                isSwitchControlEnabled: true,
                isFullKeyboardAccessEnabled: false
            )
        )
        XCTAssertTrue(
            PiPChromeView.shouldShowTopControls(
                isHoveringTopEdge: false,
                isVoiceOverEnabled: false,
                isSwitchControlEnabled: false,
                isFullKeyboardAccessEnabled: true
            )
        )
    }

    func testEditorActivityScriptRunsAtDocumentStartInMainFrameOnly() throws {
        let session = NotionWebSession()
        try session.activate(page: makePage(id: firstPageID, title: "Roadmap"))
        let webView = try XCTUnwrap(session.webView)
        let script = try XCTUnwrap(
            webView.configuration.userContentController.userScripts.first
        )

        XCTAssertEqual(script.injectionTime, .atDocumentStart)
        XCTAssertTrue(script.isForMainFrameOnly)
        XCTAssertTrue(script.source.contains("beforeinput"))
        XCTAssertTrue(script.source.contains("pointermove"))
        XCTAssertTrue(script.source.contains("focusout"))
        XCTAssertTrue(
            script.source.contains(
                "if (editableElement(event.target)) publishTypingStarted();"
            )
        )
    }

    func testEditorActivityScriptExecutesEditableEventLifecycleWithoutJavaScriptErrors() async throws {
        let webView = WKWebView()
        let session = NotionWebSession(webView: webView)
        try webView.loadHTMLString(
            """
            <!doctype html>
            <html>
              <body>
                <input id="editor" type="text">
                <script>
                  window.__perchTestErrors = [];
                  window.addEventListener('error', (event) => {
                    window.__perchTestErrors.push(event.message);
                  });
                </script>
              </body>
            </html>
            """,
            baseURL: XCTUnwrap(URL(string: "https://www.notion.so/activity-fixture"))
        )
        try await waitForJavaScriptCondition(in: webView) {
            "document.readyState === 'complete' && Boolean(document.querySelector('#editor'))"
        }

        try await dispatchEditorActivity(
            """
            const editor = document.querySelector('#editor');
            editor.focus();
            editor.dispatchEvent(new InputEvent('beforeinput', {
              bubbles: true,
              inputType: 'insertText',
              data: 'a',
            }));
            """,
            in: webView
        )
        try await waitForCondition { session.isTypingInPage }

        try await dispatchEditorActivity(
            "document.dispatchEvent(new PointerEvent('pointermove', { bubbles: true }));",
            in: webView
        )
        try await waitForCondition { !session.isTypingInPage }

        try await beginTyping(in: webView)
        try await waitForCondition { session.isTypingInPage }
        try await dispatchEditorActivity(
            "document.querySelector('#editor').blur();",
            in: webView
        )
        try await waitForCondition { !session.isTypingInPage }

        for key in ["Tab", "Escape"] {
            try await beginTyping(in: webView)
            try await waitForCondition { session.isTypingInPage }
            try await dispatchEditorActivity(
                """
                document.querySelector('#editor').dispatchEvent(
                  new KeyboardEvent('keydown', { key: '\(key)', bubbles: true })
                );
                """,
                in: webView
            )
            try await waitForCondition { !session.isTypingInPage }
        }

        let errors = try await webView.evaluateJavaScript(
            "window.__perchTestErrors"
        ) as? [String]
        XCTAssertEqual(errors, [])
    }

    func testNavigationResetsTypingActivity() throws {
        let session = NotionWebSession()
        try session.activate(page: makePage(id: firstPageID, title: "Roadmap"))
        let navigationDelegate = try XCTUnwrap(session as WKNavigationDelegate)
        session.handleEditorActivity(.typingStarted)

        try navigationDelegate.webView?(
            XCTUnwrap(session.webView),
            didStartProvisionalNavigation: nil
        )

        XCTAssertFalse(session.isTypingInPage)
    }

    func testAdoptingResolvedSPAPageResetsTypingActivity() throws {
        let session = NotionWebSession()
        try session.activate(page: makePage(id: firstPageID, title: "Roadmap"))
        session.handleEditorActivity(.typingStarted)
        let webView = try XCTUnwrap(session.webView)
        try webView.load(
            URLRequest(
                url: XCTUnwrap(
                    URL(string: "https://www.notion.so/Notes-\(secondPageID)")
                )
            )
        )

        XCTAssertFalse(session.isTypingInPage)
        XCTAssertEqual(session.activePage?.pageID, secondPageID)
    }

    func testFailureStateShowsGenericMessageAndRetryWithoutExposingWebKitErrorText() throws {
        let session = NotionWebSession()
        try session.activate(page: makePage(id: firstPageID, title: "Roadmap"))
        let navigationDelegate = try XCTUnwrap(session as WKNavigationDelegate)
        try navigationDelegate.webView?(
            XCTUnwrap(session.webView),
            didFailProvisionalNavigation: nil,
            withError: NSError(
                domain: "Test",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Request to https://www.notion.so/?token=secret failed"]
            )
        )
        let chrome = PiPChromeView(webSession: session)
        let presentation = String(reflecting: chrome.body)

        XCTAssertEqual(session.state, .failed("Notion couldn't load this page."))
        XCTAssertEqual(
            PiPDestinationChrome(isShowingCustomURL: session.isShowingCustomURL).failedLoadMessage,
            "Notion couldn't load this page."
        )
        XCTAssertTrue(presentation.contains("Try Again"))
        XCTAssertFalse(presentation.contains("secret"))
    }

    func testPiPChromeExposesAccessibleToolbarActionsWithoutRedundantHideAction() {
        let chrome = PiPChromeView(
            webSession: NotionWebSession(),
            onStash: {}
        )

        _ = chrome.body

        XCTAssertEqual(PiPChromeView.primaryActionAccessibilityLabel, "New Notion Page")
        XCTAssertEqual(PiPChromeView.primaryActionHelp, "Create a new page in Perch")
        XCTAssertEqual(PiPChromeView.pageSwitcherAccessibilityLabel, "Search Notion pages")
        XCTAssertEqual(PiPChromeView.pageSwitcherHelp, "Open Notion search (⌘K)")
        XCTAssertEqual(PiPChromeView.reloadAccessibilityLabel, "Reload current Notion page")
        XCTAssertEqual(PiPChromeView.reloadHelp, "Reload the current Notion page")
        XCTAssertEqual(PiPChromeView.stashAccessibilityLabel, "Stash Perch to Side")
        XCTAssertEqual(
            PiPChromeView.stashHelp,
            "Move Perch to the nearest screen edge"
        )
    }

    func testScrollRestorationUsesOneWebContentTransactionWithInternalRetryLoop() async throws {
        let webView = WKWebView()
        var calls: [(script: String, arguments: [String: Any])] = []
        let restoration = try DurablePageRestoration(
            pageID: firstPageID,
            validatingLastURL: XCTUnwrap(
                URL(string: "https://www.notion.com/Roadmap-\(firstPageID)")
            ),
            scrollX: 0,
            scrollY: 2000,
            scrollProgress: 0.5,
            updatedAt: Date()
        )

        NotionWebSession.restoreScroll(
            in: webView,
            restoration: restoration,
            callAsyncJavaScript: { _, script, arguments in
                calls.append((script, arguments))
                return true
            }
        )

        try await waitForCondition { calls.count == 1 }
        let call = try XCTUnwrap(calls.first)
        XCTAssertTrue(call.script.contains("new Promise"))
        XCTAssertTrue(call.script.contains("requestAnimationFrame(apply)"))
        XCTAssertTrue(call.script.contains("performance.now() + timeoutMilliseconds"))
        XCTAssertEqual(call.arguments["scrollX"] as? Double, 0)
        XCTAssertEqual(call.arguments["scrollY"] as? Double, 2000)
        XCTAssertEqual(call.arguments["scrollProgress"] as? Double, 0.5)
        XCTAssertEqual(call.arguments["timeoutMilliseconds"] as? Int, 2000)
        XCTAssertEqual(call.arguments["tolerancePixels"] as? Int, 4)
        XCTAssertEqual(call.arguments["retryDelayMilliseconds"] as? Int, 100)
    }

    func testScrollBridgeCapturesAndRestoresTheNotionPageScroller() async throws {
        let page = try makePage(id: firstPageID, title: "Roadmap")
        let fixture = """
            <!doctype html>
            <html>
              <body style="margin: 0">
                <div class="notion-frame">
                  <div id="page" class="notion-scroller vertical"
                       style="height: 200px; overflow: auto">
                    <div style="height: 2200px">
                      <div id="table" class="notion-scroller horizontal"
                           style="width: 100px; overflow: auto">
                        <div style="width: 1000px; height: 20px"></div>
                      </div>
                    </div>
                  </div>
                </div>
              </body>
            </html>
            """
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 400))
        let session = NotionWebSession(
            webView: webView,
            loadRequest: { webView, request in
                webView.loadHTMLString(fixture, baseURL: request.url)
            }
        )
        session.activate(page: page)
        try await waitForJavaScriptCondition(in: webView) {
            "document.readyState === 'complete' && Boolean(document.querySelector('#page'))"
        }

        _ = try await webView.evaluateJavaScript(
            """
            (() => {
              const scroller = document.querySelector('#page');
              scroller.scrollTop = 600;
              scroller.dispatchEvent(new Event('scroll'));
              return true;
            })();
            """
        )
        try await waitForCondition {
            session.captureActivePageRestoration()?.scrollY == 600
        }
        let restoration = try XCTUnwrap(session.captureActivePageRestoration())
        XCTAssertEqual(restoration.scrollProgress, 0.3, accuracy: 0.001)

        _ = try await webView.evaluateJavaScript(
            """
            (() => {
              const table = document.querySelector('#table');
              table.scrollLeft = 300;
              table.dispatchEvent(new Event('scroll'));
              return true;
            })();
            """
        )
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(session.captureActivePageRestoration()?.scrollX, 0)
        XCTAssertEqual(session.captureActivePageRestoration()?.scrollY, 600)

        _ = try await webView.evaluateJavaScript(
            "document.querySelector('#page').scrollTop = 0; true"
        )
        NotionWebSession.restoreScroll(in: webView, restoration: restoration)
        try await waitForJavaScriptCondition(in: webView) {
            "document.querySelector('#page').scrollTop === 600"
        }
    }

    func testSPANavigationRoutesInPlaceWithoutFullReloadWhenLiveNotionViewIsReady() throws {
        let signposter = PerformanceSignposterSpy()
        let webView = MutableURLWebView()
        var fullLoads: [URL?] = []
        var spaRequests: [NotionSPANavigationRequest] = []
        var spaTimeouts: [@MainActor () -> Void] = []
        var appliedScrolls: [DurablePageRestoration] = []

        let session = NotionWebSession(
            loadRequest: { _, request in fullLoads.append(request.url) },
            webViewFactory: { webView },
            scrollRestorer: { _, restoration in appliedScrolls.append(restoration) },
            performanceSignposter: signposter,
            spaNavigator: { _, request, completion in
                spaRequests.append(request)
                completion(true)
            },
            scheduleSPANavigationTimeout: { _, action in
                spaTimeouts.append(action)
                return AnyCancellable {}
            }
        )

        let first = try makePage(id: firstPageID, title: "First")
        let second = try makePage(id: secondPageID, title: "Second")
        let secondRestoration = try DurablePageRestoration(
            pageID: second.pageID,
            validatingLastURL: second.canonicalURL,
            scrollX: 0,
            scrollY: 240,
            scrollProgress: 0.4,
            updatedAt: Date()
        )

        session.activate(page: first)
        webView.publishURL(first.canonicalURL)
        session.webView(webView, didCommit: nil)
        session.webView(webView, didFinish: nil)
        XCTAssertEqual(fullLoads, [first.canonicalURL])

        session.activate(page: second, restoration: secondRestoration)

        XCTAssertEqual(fullLoads, [first.canonicalURL], "Eligible SPA switch must not trigger WKWebView.load immediately")
        XCTAssertEqual(spaRequests.count, 1)
        XCTAssertEqual(spaRequests.first?.targetPageID, second.pageID)
        XCTAssertEqual(spaTimeouts.count, 1)
        XCTAssertEqual(session.state, .loading)

        let request = try XCTUnwrap(spaRequests.first)
        webView.publishURL(second.canonicalURL)
        session.handleSPANavigation(
            NotionSPANavigationMessage(
                requestID: request.requestID,
                targetPageID: second.pageID,
                state: .ready
            ),
            from: webView,
            generation: 1
        )

        XCTAssertEqual(session.state, .active)
        XCTAssertEqual(session.activePage?.pageID, second.pageID)
        XCTAssertEqual(fullLoads, [first.canonicalURL])
        XCTAssertEqual(appliedScrolls, [secondRestoration])
        let spaToken = try XCTUnwrap(
            signposter.beginRecords.last { $0.operation == .spaPageSwitch }?.token
        )
        XCTAssertEqual(
            signposter.endCalls.first { $0.token == spaToken }?.outcome,
            .success
        )

        // Firing the cancelled timeout afterward must not trigger a late fallback load.
        spaTimeouts.first?()
        XCTAssertEqual(fullLoads, [first.canonicalURL])
    }

    func testSPANavigationFallsBackToFullLoadWhenTimeoutExpiresOrDispatchFails() throws {
        let signposter = PerformanceSignposterSpy()
        let webView = MutableURLWebView()
        var fullLoads: [URL?] = []
        var spaTimeouts: [@MainActor () -> Void] = []
        let dispatchState = DispatchFlagBox(value: true)

        let session = NotionWebSession(
            loadRequest: { _, request in fullLoads.append(request.url) },
            webViewFactory: { webView },
            performanceSignposter: signposter,
            spaNavigator: { _, _, completion in
                completion(dispatchState.value)
            },
            scheduleSPANavigationTimeout: { _, action in
                spaTimeouts.append(action)
                return AnyCancellable {}
            }
        )

        let first = try makePage(id: firstPageID, title: "First")
        let second = try makePage(id: secondPageID, title: "Second")
        let third = try makePage(id: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", title: "Third")

        session.activate(page: first)
        webView.publishURL(first.canonicalURL)
        session.webView(webView, didCommit: nil)
        session.webView(webView, didFinish: nil)

        // Timeout fallback path (~350 ms).
        session.activate(page: second)
        XCTAssertEqual(fullLoads, [first.canonicalURL])
        spaTimeouts.last?()
        XCTAssertEqual(fullLoads, [first.canonicalURL, second.canonicalURL])

        webView.publishURL(second.canonicalURL)
        session.webView(webView, didCommit: nil)
        session.webView(webView, didFinish: nil)

        // Immediate JS dispatch failure path.
        dispatchState.value = false
        session.activate(page: third)
        XCTAssertEqual(fullLoads, [first.canonicalURL, second.canonicalURL, third.canonicalURL])
        let failedSPACount = signposter.endCalls.filter { call in
            signposter.beginRecords.contains { $0.token == call.token && $0.operation == .spaPageSwitch }
                && call.outcome == .failure
        }.count
        XCTAssertEqual(failedSPACount, 2)
    }

    func testHotWebViewPoolKeepsTopPinnedPagesWarmAndSwapsWithoutReload() throws {
        let signposter = PerformanceSignposterSpy()
        var createdWebViews: [MutableURLWebView] = []
        var loads: [(WKWebView, URL?)] = []
        var pausedWebViews: [WKWebView] = []
        var endedEditing: [WKWebView] = []
        var focusedWebViews: [WKWebView] = []

        let session = NotionWebSession(
            loadRequest: { webView, request in loads.append((webView, request.url)) },
            webViewFactory: {
                let webView = MutableURLWebView()
                createdWebViews.append(webView)
                return webView
            },
            pauseMedia: { pausedWebViews.append($0) },
            endEditing: { endedEditing.append($0) },
            scheduleAfterAttachment: { $0() },
            focusWebView: { focusedWebViews.append($0) },
            performanceSignposter: signposter,
            hotWebViewPoolCapacity: 3
        )

        let first = try makePage(id: firstPageID, title: "First")
        let second = try makePage(id: secondPageID, title: "Second")
        session.updateHotPoolPageIDs([first.pageID, second.pageID])

        session.activate(page: first)
        let firstView = try XCTUnwrap(session.webView as? MutableURLWebView)
        firstView.publishURL(first.canonicalURL)
        session.webView(firstView, didCommit: nil)
        session.webView(firstView, didFinish: nil)

        session.activate(page: second)
        let secondView = try XCTUnwrap(session.webView as? MutableURLWebView)
        XCTAssertFalse(firstView === secondView)
        XCTAssertEqual(session.webViewPoolCount, 2)
        XCTAssertEqual(session.pooledWebViews.count, 2)
        XCTAssertEqual(pausedWebViews.count, 1)
        XCTAssertIdentical(pausedWebViews.first, firstView)
        XCTAssertIdentical(endedEditing.first, firstView)

        secondView.publishURL(second.canonicalURL)
        session.webView(secondView, didCommit: nil)
        session.webView(secondView, didFinish: nil)
        XCTAssertEqual(loads.count, 2)

        // Switching back to `first` must swap immediately with zero network loads.
        session.activate(page: first)
        XCTAssertIdentical(session.webView, firstView)
        XCTAssertEqual(session.state, .active)
        XCTAssertEqual(loads.count, 2)
        XCTAssertEqual(createdWebViews.count, 2)
        XCTAssertIdentical(focusedWebViews.last, firstView)
        XCTAssertTrue(signposter.beginCalls.contains(.hotPoolPageSwitch))

        // Switching back to `second` is also an instant pool hit.
        session.activate(page: second)
        XCTAssertIdentical(session.webView, secondView)
        XCTAssertEqual(session.state, .active)
        XCTAssertEqual(loads.count, 2)
    }

    func testHotWebViewPoolEvictsLeastRecentlyUsedInactiveSlotWhenExceedingCapacity() throws {
        var createdWebViews: [MutableURLWebView] = []
        var loads: [(WKWebView, URL?)] = []

        let session = NotionWebSession(
            loadRequest: { webView, request in loads.append((webView, request.url)) },
            webViewFactory: {
                let webView = MutableURLWebView()
                createdWebViews.append(webView)
                return webView
            },
            spaNavigator: { _, _, completion in completion(false) },
            hotWebViewPoolCapacity: 2
        )

        let first = try makePage(id: firstPageID, title: "First")
        let second = try makePage(id: secondPageID, title: "Second")
        let third = try makePage(id: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", title: "Third")
        session.updateHotPoolPageIDs([first.pageID, second.pageID, third.pageID])

        session.activate(page: first)
        let firstView = try XCTUnwrap(session.webView as? MutableURLWebView)
        firstView.publishURL(first.canonicalURL)
        session.webView(firstView, didCommit: nil)
        session.webView(firstView, didFinish: nil)

        session.activate(page: second)
        let secondView = try XCTUnwrap(session.webView as? MutableURLWebView)
        secondView.publishURL(second.canonicalURL)
        session.webView(secondView, didCommit: nil)
        session.webView(secondView, didFinish: nil)

        // Pool is full (2/2): first is LRU inactive, second is active.
        // Activating third must reuse the LRU slot (`firstView`) and keep pool size <= 2.
        session.activate(page: third)
        XCTAssertEqual(session.webViewPoolCount, 2)
        XCTAssertEqual(createdWebViews.count, 2)
        XCTAssertIdentical(session.webView, firstView)
        XCTAssertEqual(session.inactivePooledPageIDs, [second.pageID])
        XCTAssertEqual(loads.last?.1, third.canonicalURL)
    }

    func testMemoryPressureWarningEvictsInactivePoolSlotsBeforeActiveWebView() throws {
        let session = NotionWebSession(
            loadRequest: { _, _ in },
            webViewFactory: { MutableURLWebView() },
            hotWebViewPoolCapacity: 3
        )
        let first = try makePage(id: firstPageID, title: "First")
        let second = try makePage(id: secondPageID, title: "Second")
        session.updateHotPoolPageIDs([first.pageID, second.pageID])

        session.activate(page: first)
        let firstView = try XCTUnwrap(session.webView as? MutableURLWebView)
        firstView.publishURL(first.canonicalURL)
        session.webView(firstView, didCommit: nil)
        session.webView(firstView, didFinish: nil)

        session.activate(page: second)
        let secondView = try XCTUnwrap(session.webView as? MutableURLWebView)
        secondView.publishURL(second.canonicalURL)
        session.webView(secondView, didCommit: nil)
        session.webView(secondView, didFinish: nil)
        XCTAssertEqual(session.webViewPoolCount, 2)

        session.panelDidHide()

        // First warning drains inactive pooled slots while keeping the active view warm.
        session.handleMemoryPressure(.warning)
        XCTAssertEqual(session.webViewPoolCount, 1)
        XCTAssertIdentical(session.webView, secondView)
        XCTAssertNil(firstView.navigationDelegate)

        // A second warning with no inactive slots left evicts the hidden active view.
        session.handleMemoryPressure(.warning)
        XCTAssertNil(session.webView)
        XCTAssertEqual(session.webViewPoolCount, 0)
        XCTAssertEqual(session.state, .unloaded)
    }

    func testHiddenMemoryThresholdEvictsInactivePoolSlotsBeforeActiveWebView() throws {
        var memoryChecks: [@MainActor () -> Void] = []
        let session = NotionWebSession(
            loadRequest: { _, _ in },
            webViewFactory: { MutableURLWebView() },
            selectionEvaluator: { _, _, completion in
                completion(.success(NSNull()))
            },
            hiddenMemoryCheckInterval: 60,
            hiddenMemoryHighWaterBytes: 900 * 1024 * 1024,
            scheduleHiddenMemoryCheck: { _, action in
                memoryChecks.append(action)
                return AnyCancellable {}
            },
            webContentFootprintReader: { _ in 500 * 1024 * 1024 },
            hotWebViewPoolCapacity: 3
        )
        let first = try makePage(id: firstPageID, title: "First")
        let second = try makePage(id: secondPageID, title: "Second")
        session.updateHotPoolPageIDs([first.pageID, second.pageID])

        session.activate(page: first)
        let firstView = try XCTUnwrap(session.webView as? MutableURLWebView)
        firstView.publishURL(first.canonicalURL)
        session.webView(firstView, didCommit: nil)
        session.webView(firstView, didFinish: nil)

        session.activate(page: second)
        let secondView = try XCTUnwrap(session.webView as? MutableURLWebView)
        secondView.publishURL(second.canonicalURL)
        session.webView(secondView, didCommit: nil)
        session.webView(secondView, didFinish: nil)

        session.panelDidHide()
        XCTAssertEqual(session.webViewPoolCount, 2)

        // Combined RSS is 1000 MB (> 900 MB): first check trims the LRU inactive slot.
        memoryChecks.last?()
        XCTAssertEqual(session.webViewPoolCount, 1)
        XCTAssertIdentical(session.webView, secondView)
        XCTAssertEqual(session.state, .suspended)

        // Next check sees only 500 MB (<= 900 MB): active view stays warm.
        memoryChecks.last?()
        XCTAssertEqual(session.webViewPoolCount, 1)
        XCTAssertIdentical(session.webView, secondView)
    }

    func testInactivePooledRendererTerminationRetiresOnlyThatSlot() throws {
        var loads: [(WKWebView, URL?)] = []
        let session = NotionWebSession(
            loadRequest: { webView, request in loads.append((webView, request.url)) },
            webViewFactory: { MutableURLWebView() },
            hotWebViewPoolCapacity: 3
        )
        let first = try makePage(id: firstPageID, title: "First")
        let second = try makePage(id: secondPageID, title: "Second")
        session.updateHotPoolPageIDs([first.pageID, second.pageID])

        session.activate(page: first)
        let firstView = try XCTUnwrap(session.webView as? MutableURLWebView)
        firstView.publishURL(first.canonicalURL)
        session.webView(firstView, didCommit: nil)
        session.webView(firstView, didFinish: nil)

        session.activate(page: second)
        let secondView = try XCTUnwrap(session.webView as? MutableURLWebView)
        secondView.publishURL(second.canonicalURL)
        session.webView(secondView, didCommit: nil)
        session.webView(secondView, didFinish: nil)
        let loadsBeforeCrash = loads.count

        session.webViewWebContentProcessDidTerminate(firstView)

        XCTAssertIdentical(session.webView, secondView)
        XCTAssertEqual(session.state, .active)
        XCTAssertEqual(session.webViewPoolCount, 1)
        XCTAssertNil(firstView.navigationDelegate)
        XCTAssertEqual(loads.count, loadsBeforeCrash)
    }

    private func makePage(id: String, title: String) throws -> NotionPageReference {
        try NotionPageReference(
            validating: XCTUnwrap(URL(string: "https://www.notion.so/\(title)-\(id)"))
        )
    }

    private func beginTyping(in webView: WKWebView) async throws {
        try await dispatchEditorActivity(
            """
            const editor = document.querySelector('#editor');
            editor.focus();
            editor.dispatchEvent(new InputEvent('beforeinput', {
              bubbles: true,
              inputType: 'insertText',
              data: 'a',
            }));
            """,
            in: webView
        )
    }

    private func dispatchEditorActivity(
        _ source: String,
        in webView: WKWebView
    ) async throws {
        _ = try await webView.evaluateJavaScript(
            """
            (() => {
              \(source)
              return true;
            })();
            """
        )
    }

    private func waitForCondition(
        timeout: Duration = .seconds(3),
        _ condition: @escaping @MainActor () -> Bool
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            if condition() {
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw NotionWebSessionTestError.timeout
    }

    private func waitForJavaScriptCondition(
        in webView: WKWebView,
        timeout: Duration = .seconds(3),
        expression: () -> String
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            if let matches = try? await webView.evaluateJavaScript(expression()) as? Bool,
               matches
            {
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw NotionWebSessionTestError.timeout
    }

    private func validSelectionSnapshotValue(
        token: String = "selection-token"
    ) -> [String: Any] {
        [
            "version": 1,
            "token": token,
            "editablePath": [1, 2],
            "anchorPath": [0],
            "anchorOffset": 3,
            "focusPath": [0],
            "focusOffset": 7,
        ]
    }
}

private final class InteractionStateSentinel {}

private final class TrustedURLWebView: WKWebView {
    private let trustedURL: URL
    private var documentTitle: String?

    init(url: URL, title: String? = nil) {
        trustedURL = url
        documentTitle = title
        super.init(frame: .zero, configuration: WKWebViewConfiguration())
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    override var url: URL? {
        trustedURL
    }

    override var title: String? {
        documentTitle
    }

    func publishTitle(_ title: String?) {
        willChangeValue(forKey: "title")
        documentTitle = title
        didChangeValue(forKey: "title")
    }
}

private final class MutableURLWebView: WKWebView {
    private var currentURL: URL?

    init() {
        super.init(frame: .zero, configuration: WKWebViewConfiguration())
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    override var url: URL? {
        currentURL
    }

    func publishURL(_ url: URL?) {
        // WebKit's Objective-C property, and so its KVO key, is `URL`.
        willChangeValue(forKey: "URL")
        currentURL = url
        didChangeValue(forKey: "URL")
    }
}

private enum TestSelectionError: Error {
    case evaluationFailed
}

@MainActor
private final class SelectionEvaluationRecorder {
    private(set) var evaluations: [NotionEditorSelectionEvaluation] = []
    var captureCompletion: NotionEditorSelectionEvaluationCompletion?
    var captureResult: Result<Any?, Error>?

    var restoreCount: Int {
        evaluations.reduce(into: 0) { count, evaluation in
            if case .restore = evaluation {
                count += 1
            }
        }
    }

    init(captureResult: Result<Any?, Error>? = nil) {
        self.captureResult = captureResult
    }

    func evaluate(
        _: WKWebView,
        _ evaluation: NotionEditorSelectionEvaluation,
        _ completion: @escaping NotionEditorSelectionEvaluationCompletion
    ) {
        evaluations.append(evaluation)
        switch evaluation {
        case .capture:
            if let captureResult {
                completion(captureResult)
            } else {
                captureCompletion = completion
            }
        case .restore:
            completion(.success(true))
        case .insert:
            XCTFail("Unexpected insertion evaluation")
            completion(.success(false))
        case .pasteMarkdown, .appendMarkdownToPage:
            XCTFail("Unexpected markdown paste evaluation")
            completion(.success(false))
        }
    }
}

private enum NotionWebSessionTestError: Error {
    case timeout
}

@MainActor
private final class DispatchFlagBox {
    var value: Bool

    init(value: Bool) {
        self.value = value
    }
}
