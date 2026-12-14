import Foundation
import XCTest
@testable import Perch

final class NotionPageReferenceTests: XCTestCase {
    private let pageID = "0123456789abcdef0123456789abcdef"
    private let databaseID = "22222222222222222222222222222222"

    func testSluggedPageExtractsLowercaseIDTitleAndCanonicalURL() throws {
        let input = try XCTUnwrap(
            URL(string: "https://notion.com/Project-Roadmap-0123456789ABCDEF0123456789ABCDEF")
        )

        let page = try NotionPageReference(validating: input)

        XCTAssertEqual(page.pageID, pageID)
        XCTAssertEqual(page.displayTitle, "Project Roadmap")
        XCTAssertEqual(
            page.canonicalURL.absoluteString,
            "https://www.notion.com/Project-Roadmap-0123456789ABCDEF0123456789ABCDEF"
        )
    }

    func testBarePageIDHasNoDisplayTitle() throws {
        let input = try XCTUnwrap(URL(string: "https://www.notion.com/\(pageID)"))

        let page = try NotionPageReference(validating: input)

        XCTAssertEqual(page.pageID, pageID)
        XCTAssertNil(page.displayTitle)
        XCTAssertEqual(page.canonicalURL.absoluteString, "https://www.notion.com/\(pageID)")
    }

    func testHyphenatedUUIDIsAcceptedAndCanonicalComponentIsPreserved() throws {
        let input = try XCTUnwrap(
            URL(string: "https://www.notion.com/01234567-89ab-cdef-0123-456789abcdef")
        )

        let page = try NotionPageReference(validating: input)

        XCTAssertEqual(page.pageID, pageID)
        XCTAssertNil(page.displayTitle)
        XCTAssertEqual(
            page.canonicalURL.absoluteString,
            "https://www.notion.com/01234567-89ab-cdef-0123-456789abcdef"
        )
    }

    func testCanonicalURLStripsQueryAndFragmentAndNormalizesHost() throws {
        let input = try XCTUnwrap(
            URL(string: "https://notion.com/Roadmap-\(pageID)?view=table#updates")
        )

        let page = try NotionPageReference(validating: input)

        XCTAssertEqual(page.canonicalURL.absoluteString, "https://www.notion.com/Roadmap-\(pageID)")
        XCTAssertNil(page.canonicalURL.query)
        XCTAssertNil(page.canonicalURL.fragment)
    }

    func testWWWWorkspaceRoutePreservesPathWhileStrippingQueryAndFragment() throws {
        let input = try XCTUnwrap(
            URL(string: "https://www.notion.com/acme/Roadmap-\(pageID)?view=table#updates")
        )

        let page = try NotionPageReference(validating: input)

        XCTAssertEqual(page.pageID, pageID)
        XCTAssertEqual(
            page.canonicalURL.absoluteString,
            "https://www.notion.com/acme/Roadmap-\(pageID)"
        )
        XCTAssertNil(page.canonicalURL.query)
        XCTAssertNil(page.canonicalURL.fragment)
    }

    func testBareNotionComWorkspaceRouteNormalizesHostWhilePreservingPath() throws {
        let input = try XCTUnwrap(
            URL(string: "https://notion.com/acme/Roadmap-\(pageID)?view=table#updates")
        )

        let page = try NotionPageReference(validating: input)

        XCTAssertEqual(
            page.canonicalURL.absoluteString,
            "https://www.notion.com/acme/Roadmap-\(pageID)"
        )
    }

    func testCanonicalURLPreservesPercentEncodedWorkspaceSegments() throws {
        let input = try XCTUnwrap(
            URL(string: "https://www.notion.com/acme%2Fworkspace/Roadmap-\(pageID)")
        )

        let page = try NotionPageReference(validating: input)

        XCTAssertEqual(
            page.canonicalURL.absoluteString,
            "https://www.notion.com/acme%2Fworkspace/Roadmap-\(pageID)"
        )
    }

    func testAppHostRemainsAppHostWhileCanonicalURLStripsQueryAndFragment() throws {
        let input = try XCTUnwrap(
            URL(string: "https://app.notion.com/p/acme/Roadmap-\(pageID)?view=table#updates")
        )

        let page = try NotionPageReference(validating: input)

        XCTAssertEqual(page.pageID, pageID)
        XCTAssertEqual(page.displayTitle, "Roadmap")
        XCTAssertEqual(
            page.canonicalURL.absoluteString,
            "https://app.notion.com/p/acme/Roadmap-\(pageID)"
        )
        XCTAssertNil(page.canonicalURL.query)
        XCTAssertNil(page.canonicalURL.fragment)
    }

    func testLegacyNotionSoURLCanonicalizesToNotionCom() throws {
        let input = try XCTUnwrap(
            URL(string: "https://www.notion.so/Roadmap-\(pageID)?view=table#updates")
        )

        let page = try NotionPageReference(validating: input)

        XCTAssertEqual(page.canonicalURL.absoluteString, "https://www.notion.com/Roadmap-\(pageID)")
    }

    func testCredentialsAreRejected() throws {
        try assertRejected(
            "https://user:password@www.notion.com/\(pageID)",
            as: .credentialsNotAllowed
        )
    }

    func testNonHTTPSURLIsRejected() throws {
        try assertRejected("http://www.notion.com/\(pageID)", as: .unsupportedScheme)
    }

    func testWrongHostIsRejected() throws {
        try assertRejected("https://example.com/\(pageID)", as: .unsupportedHost)
        try assertRejected("https://notion.com.example.com/\(pageID)", as: .unsupportedHost)
    }

    func testWorkspaceHomeAndSearchURLsWithoutPageIDsAreRejected() throws {
        try assertRejected("https://www.notion.com", as: .missingPageID)
        try assertRejected("https://www.notion.com/workspace", as: .missingPageID)
        try assertRejected("https://www.notion.com/search", as: .missingPageID)
    }

    func testOversizedURLIsRejected() throws {
        let oversizedSlug = String(repeating: "a", count: 4_097)
        try assertRejected(
            "https://www.notion.com/\(oversizedSlug)-\(pageID)",
            as: .inputTooLong
        )
    }

    func testNotionSchemeURLsCanonicalizeToHTTPS() throws {
        let legacy = try NotionPageReference(
            validating: try XCTUnwrap(
                URL(string: "notion://www.notion.so/acme/Project-Roadmap-\(pageID)?pvs=4")
            )
        )
        XCTAssertEqual(legacy.pageID, pageID)
        XCTAssertEqual(legacy.displayTitle, "Project Roadmap")
        XCTAssertEqual(
            legacy.canonicalURL.absoluteString,
            "https://www.notion.com/acme/Project-Roadmap-\(pageID)"
        )

        let appHost = try NotionPageReference(
            validating: try XCTUnwrap(
                URL(string: "notion://app.notion.com/p/acme/Project-Roadmap-\(pageID)")
            )
        )
        XCTAssertEqual(appHost.pageID, pageID)
        XCTAssertEqual(
            appHost.canonicalURL.absoluteString,
            "https://app.notion.com/p/acme/Project-Roadmap-\(pageID)"
        )
    }

    func testDatabaseSidePeekQueryResolvesPeekedPageIDAndClearsParentSlugTitle() throws {
        let input = try XCTUnwrap(
            URL(
                string: "https://www.notion.so/Sprint-Board-\(databaseID)?v=33333333333333333333333333333333&p=\(pageID)&pm=s"
            )
        )

        let page = try NotionPageReference(validating: input)

        XCTAssertEqual(page.pageID, pageID)
        XCTAssertNil(page.displayTitle)
        XCTAssertEqual(page.canonicalURL.absoluteString, "https://www.notion.com/\(pageID)")
        XCTAssertNil(page.canonicalURL.query)
        XCTAssertNil(page.canonicalURL.fragment)
    }

    func testDatabasePeekQueryPreservesWorkspaceAndPercentEncodedSegments() throws {
        let input = try XCTUnwrap(
            URL(
                string: "https://www.notion.com/acme%2Fworkspace/Sprint-Board-\(databaseID)?v=33333333333333333333333333333333&p=\(pageID)&pm=c"
            )
        )

        let page = try NotionPageReference(validating: input)

        XCTAssertEqual(page.pageID, pageID)
        XCTAssertNil(page.displayTitle)
        XCTAssertEqual(
            page.canonicalURL.absoluteString,
            "https://www.notion.com/acme%2Fworkspace/\(pageID)"
        )
    }

    func testDatabasePeekQueryPreservesAppHostRoutePrefix() throws {
        let input = try XCTUnwrap(
            URL(
                string: "https://app.notion.com/p/acme/Sprint-Board-\(databaseID)?v=33333333333333333333333333333333&p=\(pageID)&pm=s"
            )
        )

        let page = try NotionPageReference(validating: input)

        XCTAssertEqual(page.pageID, pageID)
        XCTAssertNil(page.displayTitle)
        XCTAssertEqual(
            page.canonicalURL.absoluteString,
            "https://app.notion.com/p/acme/\(pageID)"
        )
    }

    func testDatabasePeekQueryAcceptsHyphenatedUUIDAndTrailingSlash() throws {
        let input = try XCTUnwrap(
            URL(
                string: "notion://www.notion.so/acme/\(databaseID)/?p=01234567-89AB-CDEF-0123-456789ABCDEF&pm=s"
            )
        )

        let page = try NotionPageReference(validating: input)

        XCTAssertEqual(page.pageID, pageID)
        XCTAssertNil(page.displayTitle)
        XCTAssertEqual(
            page.canonicalURL.absoluteString,
            "https://www.notion.com/acme/\(pageID)"
        )
    }

    func testDatabasePeekQueryMatchingPathIDKeepsOriginalSlugAndTitle() throws {
        let input = try XCTUnwrap(
            URL(string: "https://www.notion.com/Roadmap-\(pageID)?p=\(pageID)&pm=s")
        )

        let page = try NotionPageReference(validating: input)

        XCTAssertEqual(page.pageID, pageID)
        XCTAssertEqual(page.displayTitle, "Roadmap")
        XCTAssertEqual(
            page.canonicalURL.absoluteString,
            "https://www.notion.com/Roadmap-\(pageID)"
        )
    }

    func testInvalidPeekQueryFallsBackToPathPageID() throws {
        let input = try XCTUnwrap(
            URL(string: "https://www.notion.com/Roadmap-\(pageID)?p=not-a-page-id")
        )

        let page = try NotionPageReference(validating: input)

        XCTAssertEqual(page.pageID, pageID)
        XCTAssertEqual(page.displayTitle, "Roadmap")
        XCTAssertEqual(
            page.canonicalURL.absoluteString,
            "https://www.notion.com/Roadmap-\(pageID)"
        )
    }

    func testWorkspaceHomeAndSearchURLsWithPeekQueryAreStillRejected() throws {
        try assertRejected("https://www.notion.com/?p=\(pageID)", as: .missingPageID)
        try assertRejected("https://www.notion.com/search?p=\(pageID)", as: .missingPageID)
        try assertRejected("notion://www.notion.so/login?p=\(pageID)", as: .missingPageID)
    }

    func testNotionSchemeWithCredentialsOrWrongHostIsRejected() throws {
        try assertRejected(
            "notion://user:secret@www.notion.so/\(pageID)",
            as: .credentialsNotAllowed
        )
        try assertRejected("notion://example.com/\(pageID)", as: .unsupportedHost)
    }

    private func assertRejected(
        _ rawURL: String,
        as expectedError: NotionPageReferenceError,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let url = try XCTUnwrap(URL(string: rawURL), file: file, line: line)

        XCTAssertThrowsError(
            try NotionPageReference(validating: url),
            file: file,
            line: line
        ) { error in
            XCTAssertEqual(error as? NotionPageReferenceError, expectedError, file: file, line: line)
        }
    }
}
