import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// Serves canned responses to URLSession without a network.
final class SupervisorStubProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var respond: @Sendable (URLRequest) -> (URLResponse, Data) = { request in
        (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data("ok".utf8))
    }
    static let seen = Mutex<[URLRequest]>([])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.seen.withLock { $0.append(request) }
        let (response, data) = Self.respond(request)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite(.serialized) struct AnthropicClientTests {
    @Test func exchangerConfigurationIsEphemeralWithA60SecondTimeout() {
        let configuration = URLSessionExchanger.makeConfiguration()
        #expect(configuration.timeoutIntervalForRequest == 60)
        #expect(configuration.timeoutIntervalForResource == 60)
        #expect(configuration.httpCookieStorage == nil)
        #expect(configuration.urlCache == nil)
        #expect(configuration.urlCredentialStorage == nil)
        #expect(!configuration.httpShouldSetCookies)
        _ = URLSessionExchanger()
    }

    @Test func exchangerPostsAndReturnsTheBody() async throws {
        let configuration = URLSessionExchanger.makeConfiguration()
        configuration.protocolClasses = [SupervisorStubProtocol.self]
        let exchanger = URLSessionExchanger(configuration: configuration)
        let reply = try await exchanger.post(
            URL(string: "https://api.example.com/v1/messages")!, body: Data("{}".utf8), headers: ["x-api-key": "k"])
        #expect(reply == HTTPReply(status: 200, body: Data("ok".utf8)))
        let request = try #require(SupervisorStubProtocol.seen.withLock { $0.last })
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "x-api-key") == "k")
    }

    /// Z3 M13: no redirect is followed, so the key header never travels to where one points.
    @Test func exchangerFollowsNoRedirect() async {
        let delegate = URLSessionExchanger.NoRedirects()
        let url = URL(string: "https://api.example.com/v1/messages")!
        let response = HTTPURLResponse(url: url, statusCode: 307, httpVersion: nil, headerFields: ["Location": "https://elsewhere.example/"])!
        let session = URLSession(configuration: .ephemeral)
        let task = session.dataTask(with: url)
        #expect(await delegate.urlSession(
            session, task: task, willPerformHTTPRedirection: response, newRequest: URLRequest(url: URL(string: "https://elsewhere.example/")!)) == nil)
        task.cancel()
        session.invalidateAndCancel()
    }

    @Test func exchangerRefusesANonHTTPResponse() async throws {
        let configuration = URLSessionExchanger.makeConfiguration()
        configuration.protocolClasses = [SupervisorStubProtocol.self]
        let previous = SupervisorStubProtocol.respond
        SupervisorStubProtocol.respond = { request in
            (URLResponse(url: request.url!, mimeType: nil, expectedContentLength: 0, textEncodingName: nil), Data())
        }
        defer { SupervisorStubProtocol.respond = previous }
        await #expect(throws: URLSessionExchanger.NotHTTPResponse.self) {
            _ = try await URLSessionExchanger(configuration: configuration).post(
                URL(string: "https://api.example.com/")!, body: Data(), headers: [:])
        }
    }

    @Test func sendsTheKeyOnlyAsAHeader() async throws {
        let http = FakeHTTP([.reply(Responses.text("hi"))])
        let result = await AnthropicClient(http: http).send(Data("{\"a\":1}".utf8), apiKey: testKey)
        #expect(try result.get().content.first?["text"] == .string("hi"))
        let request = try #require(http.requests.first)
        #expect(request.url == URL(string: "https://api.anthropic.com/v1/messages")!)
        #expect(request.headers == [
            "x-api-key": testKey, "anthropic-version": "2023-06-01", "content-type": "application/json",
        ])
        #expect(!request.text.contains(testKey))
    }

    @Test func transportFailures() async {
        let result = await AnthropicClient(http: FakeHTTP([.fail])).send(Data(), apiKey: testKey)
        #expect(result == .failure(.transport))
    }

    @Test func classifiesErrors() {
        #expect(AnthropicClient.classify(Responses.text("x")) == nil)
        #expect(AnthropicClient.classify(Responses.error(401)) == .keyRejected)
        #expect(AnthropicClient.classify(Responses.error(403)) == .keyRejected)
        #expect(AnthropicClient.classify(Responses.error(429)) == .rateLimited)
        #expect(AnthropicClient.classify(Responses.error(529)) == .rateLimited)
        #expect(AnthropicClient.classify(Responses.error(402, message: "")) == .billing("billing error"))
        #expect(AnthropicClient.classify(Responses.error(402, message: "pay up")) == .billing("pay up"))
        #expect(AnthropicClient.classify(Responses.error(
            400, type: "invalid_request_error", message: "Your credit balance is too low to access the API."))
            == .billing("Your credit balance is too low to access the API."))
        #expect(AnthropicClient.classify(Responses.error(400, type: "billing_error", message: "x")) == .billing("x"))
        #expect(AnthropicClient.classify(Responses.error(400, type: "invalid_request_error", message: "bad\nfield"))
            == .rejected(status: 400, message: "bad field"))
        #expect(AnthropicClient.classify(HTTPReply(status: 500, body: Data("<html>".utf8)))
            == .rejected(status: 500, message: ""))
        let long = Responses.error(400, message: "billing " + String(repeating: "x", count: 1000))
        guard case .billing(let message)? = AnthropicClient.classify(long) else {
            Issue.record("expected billing")
            return
        }
        #expect(message.utf8.count <= AnthropicClient.maxMessageBytes)
    }

    @Test func parsesResponses() throws {
        let usage: JSONValue = .object([
            "input_tokens": .number(10), "output_tokens": .number(20), "cache_read_input_tokens": .number(30),
            "cache_creation_input_tokens": .number(-4),
        ])
        let parsed = try AnthropicClient.parse(Responses.text("hello", usage: usage).body).get()
        #expect(parsed.stopReason == "end_turn")
        #expect(parsed.usage.inputTokens == 10 && parsed.usage.outputTokens == 20)
        #expect(parsed.usage.cacheReadTokens == 30 && parsed.usage.cacheCreationTokens == 0)
        let huge = try AnthropicClient.parse(Responses.text("x", usage: .object([
            "input_tokens": .number(1e20), "output_tokens": .number(1),
        ])).body).get()
        #expect(huge.usage.inputTokens == 1_000_000_000_000)
    }

    @Test(arguments: [
        Data("not json".utf8),
        Responses.body(.object(["content": .array([]), "stop_reason": .string("end_turn")])),
        Responses.body(.object([
            "content": .array([]), "stop_reason": .string("end_turn"),
            "usage": .object(["input_tokens": .string("1"), "output_tokens": .number(1)]),
        ])),
        Responses.body(.object(["content": .string("x"), "stop_reason": .string("end_turn"), "usage": Responses.usage()])),
        Data(count: AnthropicClient.maxResponseBytes + 1),
    ])
    func rejectsMalformedResponses(_ body: Data) {
        guard case .failure(.badResponse) = AnthropicClient.parse(body) else {
            Issue.record("expected badResponse")
            return
        }
    }
}
