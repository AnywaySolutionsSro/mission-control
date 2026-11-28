import Foundation
import MCProtocol

/// The status and body of one HTTP response.
struct HTTPReply: Sendable, Equatable {
    let status: Int
    let body: Data
}

/// Minimal HTTPS POST seam (like `HTTPPosting`, but returning the body) so the supervisor
/// can be tested without a network.
protocol HTTPExchanging: Sendable {
    func post(_ url: URL, body: Data, headers: [String: String]) async throws -> HTTPReply
}

struct URLSessionExchanger: HTTPExchanging {
    struct NotHTTPResponse: Error {}

    static let timeout: TimeInterval = 60
    private let session: URLSession

    init(configuration: URLSessionConfiguration = URLSessionExchanger.makeConfiguration()) {
        session = URLSession(configuration: configuration)
    }

    /// Ephemeral, 60 second timeouts, and no cookies, cache or credential storage.
    static func makeConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        return configuration
    }

    func post(_ url: URL, body: Data, headers: [String: String]) async throws -> HTTPReply {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw NotHTTPResponse() }
        return HTTPReply(status: http.statusCode, body: data)
    }
}

/// Why a Messages API request gave no answer.
enum AnthropicError: Error, Equatable, Sendable {
    /// 401/403: the key is wrong or revoked.
    case keyRejected
    /// 429/529: back off; never retried in a tight loop.
    case rateLimited
    /// The API refused for credit or billing reasons (its message, bounded): the supervisor
    /// stops, so it can never drift onto purchased credits.
    case billing(String)
    case rejected(status: Int, message: String)
    /// No response (network, timeout): the request may have been billed.
    case transport
    case badResponse(String)
}

/// One assistant message from the Messages API.
struct MessagesResponse: Equatable, Sendable {
    let content: [JSONValue]
    let stopReason: String
    let usage: SupervisorUsage
}

/// `POST https://api.anthropic.com/v1/messages` with the key in `x-api-key` only.
struct AnthropicClient: Sendable {
    static let endpoint = URL(string: "https://api.anthropic.com/v1/messages")!
    static let version = "2023-06-01"
    static let maxResponseBytes = 4 << 20
    static let maxMessageBytes = 300

    let http: any HTTPExchanging

    func send(_ body: Data, apiKey: String) async -> Result<MessagesResponse, AnthropicError> {
        let headers = ["x-api-key": apiKey, "anthropic-version": Self.version, "content-type": "application/json"]
        let reply: HTTPReply
        do {
            reply = try await http.post(Self.endpoint, body: body, headers: headers)
        } catch {
            return .failure(.transport)
        }
        if let error = Self.classify(reply) { return .failure(error) }
        return Self.parse(reply.body)
    }

    /// `nil` for a 200 response.
    static func classify(_ reply: HTTPReply) -> AnthropicError? {
        guard reply.status != 200 else { return nil }
        let error = (try? JSONDecoder().decode(JSONValue.self, from: reply.body))?["error"]
        let type = error?["type"]?.stringValue ?? ""
        let message = SupervisorText.line(error?["message"]?.stringValue ?? "", maxBytes: maxMessageBytes)
        switch reply.status {
        case 401, 403:
            return .keyRejected
        case 429, 529:
            return .rateLimited
        case 402:
            return .billing(message.isEmpty ? "billing error" : message)
        case 400 where type == "billing_error" || ["credit", "billing"].contains(where: message.lowercased().contains):
            return .billing(message)
        default:
            return .rejected(status: reply.status, message: message)
        }
    }

    static func parse(_ body: Data) -> Result<MessagesResponse, AnthropicError> {
        guard body.count <= maxResponseBytes else { return .failure(.badResponse("response too large")) }
        guard let value = try? JSONDecoder().decode(JSONValue.self, from: body),
              case .array(let content)? = value["content"],
              let stopReason = value["stop_reason"]?.stringValue,
              let usage = value["usage"], case .number? = usage["input_tokens"], case .number? = usage["output_tokens"]
        else { return .failure(.badResponse("not a Messages API response")) }
        var counts = SupervisorUsage()
        counts.inputTokens = tokens(usage["input_tokens"])
        counts.outputTokens = tokens(usage["output_tokens"])
        counts.cacheReadTokens = tokens(usage["cache_read_input_tokens"])
        counts.cacheCreationTokens = tokens(usage["cache_creation_input_tokens"])
        return .success(MessagesResponse(content: content, stopReason: stopReason, usage: counts))
    }

    private static func tokens(_ value: JSONValue?) -> Int {
        guard case .number(let number)? = value, number.isFinite, number >= 0 else { return 0 }
        return Int(min(number, 1e12))
    }
}
