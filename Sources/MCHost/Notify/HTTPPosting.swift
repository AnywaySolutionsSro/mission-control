import Foundation

/// Minimal HTTP POST seam so the notifier can be tested without a network.
public protocol HTTPPosting: Sendable {
    /// Posts `body` to `url` and returns the HTTP status code.
    func post(_ url: URL, body: Data, headers: [String: String]) async throws -> Int
}

public struct URLSessionPoster: HTTPPosting {
    public struct NotHTTPResponse: Error {}

    private let session: URLSession

    public init() {
        self.init(configuration: Self.makeConfiguration())
    }

    init(configuration: URLSessionConfiguration) {
        session = URLSession(configuration: configuration)
    }

    /// Ephemeral, 10 second timeouts, and no cookies, cache or credential storage.
    static func makeConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 10
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        return configuration
    }

    public func post(_ url: URL, body: Data, headers: [String: String]) async throws -> Int {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        let (_, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw NotHTTPResponse() }
        return http.statusCode
    }
}
