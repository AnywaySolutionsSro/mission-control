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

/// HTTPS POST whose answer is read as it arrives, line by line (server-sent events). Only a
/// 200 answer is read in lines; any other status's body comes back whole, at most
/// `maxErrorBytes`, for `AnthropicClient.classify`.
protocol HTTPStreaming: Sendable {
    /// Posts `body`; `onLine` gets each line of a 200 answer (newline removed) and may throw
    /// to stop reading. The reply's body is empty for a 200 answer.
    func stream(_ url: URL, body: Data, headers: [String: String], onLine: (String) async throws -> Void) async throws
        -> HTTPReply
}

/// Cuts bytes into lines of at most `maxLineBytes` (CR before LF dropped).
struct LineSplitter {
    struct TooLong: Error {}

    static let maxLineBytes = 1 << 20
    private var line: [UInt8] = []

    /// The line `byte` ends, if it ends one.
    mutating func feed(_ byte: UInt8) throws -> String? {
        guard byte == UInt8(ascii: "\n") else {
            guard line.count < Self.maxLineBytes else { throw TooLong() }
            line.append(byte)
            return nil
        }
        if line.last == UInt8(ascii: "\r") { line.removeLast() }
        defer { line.removeAll(keepingCapacity: true) }
        return String(decoding: line, as: UTF8.self)
    }

    /// What is left after the last newline, if anything.
    func finish() -> String? {
        line.isEmpty ? nil : String(decoding: line, as: UTF8.self)
    }
}

struct URLSessionExchanger: HTTPExchanging, HTTPStreaming {
    struct NotHTTPResponse: Error {}

    static let timeout: TimeInterval = 60
    private let session: URLSession
    /// The session streamed answers use: the same settings, with the stream's own bounds as a
    /// backstop to the client's watch (`AnthropicClient.streamIdleTimeout`, `streamTotalTimeout`).
    private let streamSession: URLSession

    /// Both sessions follow no redirect (`NoRedirects`): the API key is a custom header, which a
    /// redirect would carry to wherever it points (Z3 M13). A 3xx comes back as the answer and
    /// is refused as any status but 200 is.
    init(configuration: URLSessionConfiguration = URLSessionExchanger.makeConfiguration()) {
        session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        streamSession = URLSession(configuration: Self.streamConfiguration(configuration), delegate: NoRedirects(), delegateQueue: nil)
    }

    /// Refuses every redirect: the redirect's own response is the answer.
    final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest
        ) async -> URLRequest? {
            nil
        }
    }

    /// `configuration` with the stream's timeouts: idle as the client's, whole a little longer.
    static func streamConfiguration(_ configuration: URLSessionConfiguration) -> URLSessionConfiguration {
        let streaming = configuration.copy() as! URLSessionConfiguration
        streaming.timeoutIntervalForRequest = AnthropicClient.streamIdleTimeout
        streaming.timeoutIntervalForResource = AnthropicClient.streamTotalTimeout + 10
        return streaming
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

    /// The most of a refused streamed request's body that is read.
    static let maxErrorBytes = 64 << 10

    func post(_ url: URL, body: Data, headers: [String: String]) async throws -> HTTPReply {
        let (data, response) = try await session.data(for: Self.request(url, body: body, headers: headers))
        guard let http = response as? HTTPURLResponse else { throw NotHTTPResponse() }
        return HTTPReply(status: http.statusCode, body: data)
    }

    func stream(_ url: URL, body: Data, headers: [String: String], onLine: (String) async throws -> Void) async throws
        -> HTTPReply
    {
        let (bytes, response) = try await streamSession.bytes(for: Self.request(url, body: body, headers: headers))
        guard let http = response as? HTTPURLResponse else { throw NotHTTPResponse() }
        guard http.statusCode == 200 else {
            var data = Data()
            for try await byte in bytes {
                guard data.count < Self.maxErrorBytes else { break }
                data.append(byte)
            }
            return HTTPReply(status: http.statusCode, body: data)
        }
        var splitter = LineSplitter()
        for try await byte in bytes {
            if let line = try splitter.feed(byte) { try await onLine(line) }
        }
        if let rest = splitter.finish() { try await onLine(rest) }
        return HTTPReply(status: 200, body: Data())
    }

    private static func request(_ url: URL, body: Data, headers: [String: String]) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        return request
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
    /// The clock and the sleep a streamed answer's watch reads (`stream`); tests pass virtual ones.
    var clock: @Sendable () -> Date = { Date() }
    var sleep: @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) }

    static func headers(_ apiKey: String) -> [String: String] {
        ["x-api-key": apiKey, "anthropic-version": version, "content-type": "application/json"]
    }

    func send(_ body: Data, apiKey: String) async -> Result<MessagesResponse, AnthropicError> {
        let headers = Self.headers(apiKey)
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
        return .success(MessagesResponse(content: content, stopReason: stopReason, usage: Self.usage(usage)))
    }

    /// The token counts of a `usage` object; a missing or unusable count is 0.
    static func usage(_ usage: JSONValue) -> SupervisorUsage {
        var counts = SupervisorUsage()
        counts.inputTokens = tokens(usage["input_tokens"])
        counts.outputTokens = tokens(usage["output_tokens"])
        counts.cacheReadTokens = tokens(usage["cache_read_input_tokens"])
        counts.cacheCreationTokens = tokens(usage["cache_creation_input_tokens"])
        return counts
    }

    private static func tokens(_ value: JSONValue?) -> Int {
        guard case .number(let number)? = value, number.isFinite, number >= 0 else { return 0 }
        return Int(min(number, 1e12))
    }
}
