import Foundation

public enum NotionPageReferenceError: Error, Equatable, Sendable {
    case inputTooLong
    case unsupportedScheme
    case unsupportedHost
    case credentialsNotAllowed
    case missingPageID
}

public struct NotionPageReference: Equatable, Hashable, Sendable {
    public let pageID: String
    public let canonicalURL: URL
    public let displayTitle: String?

    private static let maximumURLLength = 4_096
    private static let supportedSchemes = [
        "https",
        "notion",
    ]
    private static let supportedHosts = [
        "app.notion.com",
        "notion.com",
        "www.notion.com",
        "notion.so",
        "www.notion.so",
    ]

    public init(validating url: URL) throws {
        guard url.absoluteString.utf8.count <= Self.maximumURLLength else {
            throw NotionPageReferenceError.inputTooLong
        }
        guard let scheme = url.scheme?.lowercased(), Self.supportedSchemes.contains(scheme) else {
            throw NotionPageReferenceError.unsupportedScheme
        }
        guard url.user == nil, url.password == nil else {
            throw NotionPageReferenceError.credentialsNotAllowed
        }
        guard let host = url.host?.lowercased(), Self.supportedHosts.contains(host) else {
            throw NotionPageReferenceError.unsupportedHost
        }

        let component = url.lastPathComponent
        let pathExtraction = try Self.extractPageID(from: component)

        guard let inputComponents = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw NotionPageReferenceError.missingPageID
        }

        let peekPageID = Self.extractPeekPageID(from: inputComponents.queryItems)
        let resolvesPeekPage = peekPageID != nil && peekPageID != pathExtraction.pageID
        let resolvedPageID = peekPageID ?? pathExtraction.pageID

        var canonicalComponents = URLComponents()
        canonicalComponents.scheme = "https"
        canonicalComponents.host = host == "app.notion.com" ? host : "www.notion.com"
        if resolvesPeekPage {
            canonicalComponents.percentEncodedPath = Self.replacingLastPathSegment(
                in: inputComponents.percentEncodedPath,
                with: resolvedPageID
            )
        } else {
            canonicalComponents.percentEncodedPath = inputComponents.percentEncodedPath
        }

        guard let canonicalURL = canonicalComponents.url else {
            throw NotionPageReferenceError.missingPageID
        }

        pageID = resolvedPageID
        self.canonicalURL = canonicalURL
        displayTitle = resolvesPeekPage
            ? nil
            : Self.displayTitle(from: pathExtraction.titlePrefix)
    }

    func resolvingDisplayTitle(_ rawTitle: String?) -> Self {
        guard let title = Self.normalizedDocumentTitle(rawTitle) else { return self }
        return Self(pageID: pageID, canonicalURL: canonicalURL, displayTitle: title)
    }

    private init(pageID: String, canonicalURL: URL, displayTitle: String?) {
        self.pageID = pageID
        self.canonicalURL = canonicalURL
        self.displayTitle = displayTitle
    }

    private static func extractPageID(from component: String) throws -> (pageID: String, titlePrefix: String) {
        guard !component.isEmpty else {
            throw NotionPageReferenceError.missingPageID
        }

        var cursor = component.endIndex
        var identifierCharacters: [Character] = []

        while cursor > component.startIndex, identifierCharacters.count < 32 {
            let precedingIndex = component.index(before: cursor)
            let character = component[precedingIndex]
            cursor = precedingIndex

            if character == "-" {
                continue
            }
            guard character.isASCIIHexDigit else {
                throw NotionPageReferenceError.missingPageID
            }
            identifierCharacters.append(character)
        }

        guard identifierCharacters.count == 32 else {
            throw NotionPageReferenceError.missingPageID
        }

        let pageID = String(identifierCharacters.reversed()).lowercased()
        return (pageID, String(component[..<cursor]))
    }

    private static func extractPeekPageID(from queryItems: [URLQueryItem]?) -> String? {
        guard let rawValue = queryItems?.first(where: { $0.name == "p" })?.value,
              !rawValue.isEmpty
        else {
            return nil
        }
        return extractExactPageID(from: rawValue)
    }

    private static func extractExactPageID(from rawValue: String) -> String? {
        if rawValue.count == 32, rawValue.allSatisfy(\.isASCIIHexDigit) {
            return rawValue.lowercased()
        }
        // Standard hyphenated UUID: 8-4-4-4-12.
        guard rawValue.count == 36 else { return nil }
        let segments = rawValue.split(separator: "-", omittingEmptySubsequences: false)
        guard segments.map(\.count) == [8, 4, 4, 4, 12],
              segments.allSatisfy({ $0.allSatisfy(\.isASCIIHexDigit) })
        else {
            return nil
        }
        return segments.joined().lowercased()
    }

    private static func replacingLastPathSegment(
        in percentEncodedPath: String,
        with replacement: String
    ) -> String {
        var trimmed = percentEncodedPath
        while trimmed.count > 1, trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        guard let slashIndex = trimmed.lastIndex(of: "/") else {
            return "/\(replacement)"
        }
        return String(trimmed[...slashIndex]) + replacement
    }

    private static func displayTitle(from prefix: String) -> String? {
        let title = prefix
            .trimmingCharacters(in: CharacterSet(charactersIn: "- "))
            .replacingOccurrences(of: "-", with: " ")
            .split(whereSeparator: \Character.isWhitespace)
            .joined(separator: " ")
        return title.isEmpty ? nil : title
    }

    private static func normalizedDocumentTitle(_ rawTitle: String?) -> String? {
        guard var title = rawTitle?
            .split(whereSeparator: \Character.isWhitespace)
            .joined(separator: " "),
            !title.isEmpty,
            title.caseInsensitiveCompare("Notion") != .orderedSame
        else {
            return nil
        }

        for suffix in [" | Notion", " – Notion", " — Notion", " - Notion"]
        where title.hasSuffix(suffix) {
            title.removeLast(suffix.count)
            break
        }
        return title.isEmpty ? nil : title
    }
}

private extension Character {
    var isASCIIHexDigit: Bool {
        unicodeScalars.count == 1 && unicodeScalars.allSatisfy { scalar in
            switch scalar.value {
            case 48 ... 57, 65 ... 70, 97 ... 102:
                true
            default:
                false
            }
        }
    }
}
