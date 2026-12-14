import Foundation

protocol AnalyticsTransporting: Sendable {
    /// Sends one batch. Throws when the request fails or the server refuses it.
    func send(_ body: Data, to url: URL) async throws
}

enum AnalyticsTransportError: Error, Equatable {
    case unexpectedStatus(Int)
}

/// Posts batches with an ephemeral session: no cookies, no cache, nothing
/// shared with the Notion web view's website data.
struct URLSessionAnalyticsTransport: AnalyticsTransporting {
    private let session: URLSession

    init(session: URLSession = URLSession(configuration: .ephemeral)) {
        self.session = session
    }

    func send(_ body: Data, to url: URL) async throws {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpShouldHandleCookies = false
        let (_, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw AnalyticsTransportError.unexpectedStatus(http.statusCode)
        }
    }
}
