import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// Server-sent events of streamed Messages API answers.
enum SSE {
    static func data(_ value: JSONValue) -> String {
        "data: " + String(decoding: try! JSONEncoder().encode(value), as: UTF8.self)
    }

    static func start(input: Double = 1000) -> [String] {
        ["event: message_start", data(.object([
            "type": .string("message_start"),
            "message": .object(["usage": .object(["input_tokens": .number(input), "output_tokens": .number(1)])]),
        ])), ""]
    }

    static func textBlock(_ index: Int, _ chunks: [String]) -> [String] {
        [data(.object([
            "type": .string("content_block_start"), "index": .number(Double(index)),
            "content_block": .object(["type": .string("text"), "text": .string("")]),
        ]))] + chunks.map { chunk in
            data(.object([
                "type": .string("content_block_delta"), "index": .number(Double(index)),
                "delta": .object(["type": .string("text_delta"), "text": .string(chunk)]),
            ]))
        } + [data(.object(["type": .string("content_block_stop"), "index": .number(Double(index))]))]
    }

    static func toolBlock(_ index: Int, name: String, json: [String], id: String = "toolu_1") -> [String] {
        [data(.object([
            "type": .string("content_block_start"), "index": .number(Double(index)),
            "content_block": .object(["type": .string("tool_use"), "id": .string(id), "name": .string(name), "input": .object([:])]),
        ]))] + json.map { part in
            data(.object([
                "type": .string("content_block_delta"), "index": .number(Double(index)),
                "delta": .object(["type": .string("input_json_delta"), "partial_json": .string(part)]),
            ]))
        }
    }

    static func end(_ stop: String = "end_turn", output: Double = 100) -> [String] {
        [data(.object([
            "type": .string("message_delta"), "delta": .object(["stop_reason": .string(stop)]),
            "usage": .object(["output_tokens": .number(output)]),
        ])), data(.object(["type": .string("message_stop")])), data(.object(["type": .string("ping")]))]
    }

    static func text(_ chunks: [String]) -> [String] {
        start() + textBlock(0, chunks) + end()
    }
}

/// An exchanger that streams: each request is answered with the next script of lines (or a
/// status and body). Records the requests. With `gate`, each request waits for a release.
final class FakeStreamHTTP: HTTPExchanging, HTTPStreaming, Sendable {
    enum Script: Sendable {
        case lines([String])
        case status(Int, Data)
        case fail
        /// These lines, then the connection is lost.
        case linesThenFail([String])
    }

    private let state = Mutex<(scripts: [Script], bodies: [JSONValue], posts: Int)>(([], [], 0))

    init(_ scripts: [Script]) {
        state.withLock { $0.scripts = scripts }
    }

    var bodies: [JSONValue] { state.withLock { $0.bodies } }
    var posts: Int { state.withLock { $0.posts } }

    func post(_ url: URL, body: Data, headers: [String: String]) async throws -> HTTPReply {
        state.withLock { $0.posts += 1 }
        return Responses.text("whole")
    }

    func stream(_ url: URL, body: Data, headers: [String: String], onLine: (String) async throws -> Void) async throws
        -> HTTPReply
    {
        let script: Script = state.withLock { state in
            state.bodies.append((try? JSONDecoder().decode(JSONValue.self, from: body)) ?? .null)
            return state.scripts.isEmpty ? .lines(SSE.text(["default"])) : state.scripts.removeFirst()
        }
        switch script {
        case .lines(let lines):
            for line in lines { try await onLine(line) }
            return HTTPReply(status: 200, body: Data())
        case .status(let status, let data):
            return HTTPReply(status: status, body: data)
        case .fail:
            throw URLError(.networkConnectionLost)
        case .linesThenFail(let lines):
            for line in lines { try await onLine(line) }
            throw URLError(.networkConnectionLost)
        }
    }
}

/// Serves canned responses to URLSession for this suite alone.
final class StreamStubProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var respond: @Sendable (URLRequest) -> (URLResponse, Data) = { request in
        (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data())
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let (response, data) = Self.respond(request)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite(.serialized, .timeLimit(.minutes(1))) struct MessagesStreamTests {
    static func read(_ lines: [String]) -> (texts: [String], result: Result<MessagesResponse, AnthropicError>) {
        var stream = MessagesStream()
        var texts: [String] = []
        do {
            for line in lines {
                if let text = try stream.read(line) { texts.append(text) }
            }
        } catch let failure as MessagesStream.Failure {
            return (texts, .failure(failure.error))
        } catch {
            return (texts, .failure(.transport))
        }
        return (texts, stream.response())
    }

    @Test func aStreamedAnswerComesTogetherAsTheWholeOne() throws {
        let lines = SSE.start(input: 1200) + SSE.textBlock(0, ["Hel", "", "lo"])
            + SSE.toolBlock(1, name: "read_file", json: [#"{"pa"#, #"th":"a"}"#])
            + SSE.toolBlock(2, name: "list_ideas", json: [], id: "toolu_2") + SSE.end("tool_use", output: 70)
        let (texts, result) = Self.read(lines)
        #expect(texts == ["Hel", "lo"])
        let response = try result.get()
        #expect(response.stopReason == "tool_use")
        #expect(response.usage.inputTokens == 1200 && response.usage.outputTokens == 70)
        #expect(response.content.count == 3)
        #expect(response.content[0] == .object(["type": .string("text"), "text": .string("Hello")]))
        #expect(response.content[1]["input"] == .object(["path": .string("a")]))
        #expect(response.content[2]["input"] == .object([:]) && response.content[2]["id"] == .string("toolu_2"))
        // A block of a kind it does not know is kept as it came.
        let other = SSE.start() + [SSE.data(.object([
            "type": .string("content_block_start"), "index": .number(0),
            "content_block": .object(["type": .string("thinking"), "thinking": .string("")]),
        ]))] + SSE.end()
        #expect(try Self.read(other).result.get().content == [.object(["type": .string("thinking"), "thinking": .string("")])])
    }

    @Test func aBrokenOrHostileStreamIsABadResponse() {
        func failure(_ lines: [String]) -> AnthropicError? {
            if case .failure(let error) = Self.read(lines).result { return error }
            return nil
        }
        #expect(failure(SSE.textBlock(0, ["x"]) + SSE.end()) == .badResponse("the stream ended early"))
        #expect(failure(SSE.start() + SSE.textBlock(0, ["x"])) == .badResponse("the stream ended early"))
        #expect(failure(["data: {nope"]) == .badResponse("not a Messages API event"))
        #expect(failure(SSE.start() + [SSE.data(.object(["type": .string("error"), "error": .object([:])]))])
            == .badResponse("the stream ended with an error"))
        for index in [-1.0, 64, 1.5] {
            let block = SSE.data(.object([
                "type": .string("content_block_start"), "index": .number(index), "content_block": .object([:]),
            ]))
            #expect(failure(SSE.start() + [block]) == .badResponse("a block out of range"))
        }
        let stray = SSE.data(.object([
            "type": .string("content_block_delta"), "index": .number(0),
            "delta": .object(["type": .string("text_delta"), "text": .string("x")]),
        ]))
        #expect(failure(SSE.start() + [stray]) == .badResponse("a delta for no block of its kind"))
        #expect(failure(SSE.start() + SSE.toolBlock(0, name: "t", json: ["{"]) + SSE.end())
            == .badResponse("a tool's input was not JSON"))
        let huge = String(repeating: "x", count: AnthropicClient.maxResponseBytes)
        #expect(failure(SSE.start() + [": " + huge]) == .badResponse("response too large"))
    }

    @Test func linesAreSplitAndBounded() throws {
        var splitter = LineSplitter()
        var lines: [String] = []
        for byte in Array("a\r\nb\n\nc".utf8) {
            if let line = try splitter.feed(byte) { lines.append(line) }
        }
        #expect(lines == ["a", "b", ""] && splitter.finish() == "c")
        #expect(LineSplitter().finish() == nil)
        var long = LineSplitter()
        #expect(throws: LineSplitter.TooLong.self) {
            for _ in 0...LineSplitter.maxLineBytes { _ = try long.feed(UInt8(ascii: "x")) }
        }
    }

    @Test func theExchangerStreamsLinesAndReturnsARefusalsBody() async throws {
        let configuration = URLSessionExchanger.makeConfiguration()
        configuration.protocolClasses = [StreamStubProtocol.self]
        let previous = StreamStubProtocol.respond
        defer { StreamStubProtocol.respond = previous }
        StreamStubProtocol.respond = { request in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data("one\ntwo".utf8))
        }
        let exchanger = URLSessionExchanger(configuration: configuration)
        let url = URL(string: "https://api.example.com/v1/messages")!
        let seen = Mutex<[String]>([])
        let reply = try await exchanger.stream(url, body: Data("{}".utf8), headers: ["x-api-key": "k"]) { line in
            seen.withLock { $0.append(line) }
        }
        #expect(reply == HTTPReply(status: 200, body: Data()) && seen.withLock { $0 } == ["one", "two"])
        StreamStubProtocol.respond = { request in
            (HTTPURLResponse(url: request.url!, statusCode: 429, httpVersion: nil, headerFields: nil)!, Data("slow".utf8))
        }
        let refused = try await exchanger.stream(url, body: Data(), headers: [:]) { _ in Issue.record("no lines") }
        #expect(refused == HTTPReply(status: 429, body: Data("slow".utf8)))
        // A long refusal is read up to its bound, no further.
        StreamStubProtocol.respond = { request in
            (HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!,
             Data(repeating: 0x78, count: URLSessionExchanger.maxErrorBytes + 4_096))
        }
        let long = try await exchanger.stream(url, body: Data(), headers: [:]) { _ in }
        #expect(long.status == 500 && long.body.count == URLSessionExchanger.maxErrorBytes)
        StreamStubProtocol.respond = { request in
            (URLResponse(url: request.url!, mimeType: nil, expectedContentLength: 0, textEncodingName: nil), Data())
        }
        await #expect(throws: URLSessionExchanger.NotHTTPResponse.self) {
            _ = try await exchanger.stream(url, body: Data(), headers: [:]) { _ in }
        }
    }

    @Test func theClientStreamsWhenItCanAndClassifiesWhatItCannotRead() async throws {
        let http = FakeStreamHTTP([
            .lines(SSE.text(["Hi ", "there"])), .status(401, Data()), .fail, .lines(["data: {"]),
        ])
        let client = AnthropicClient(http: http)
        #expect(client.canStream && !AnthropicClient(http: FakeHTTP()).canStream)
        let texts = Mutex<[String]>([])
        let answer = try await client.stream(Data("{}".utf8), apiKey: testKey) { text in texts.withLock { $0.append(text) } }.result.get()
        #expect(texts.withLock { $0 } == ["Hi ", "there"] && answer.content.first?["text"] == .string("Hi there"))
        // A refusal is charged as a whole one; a lost connection its reservation; a broken stream what it reported (nothing yet).
        let refused = await client.stream(Data(), apiKey: testKey) { _ in }
        #expect(refused.result == .failure(.keyRejected) && refused.charge == nil)
        let lost = await client.stream(Data(), apiKey: testKey) { _ in }
        #expect(lost.result == .failure(.transport) && lost.charge == .reservation)
        let broken = await client.stream(Data(), apiKey: testKey) { _ in }
        #expect(broken.result == .failure(.badResponse("not a Messages API event")) && broken.charge == .reservation)
        // An exchanger that cannot stream answers whole.
        let whole = try await AnthropicClient(http: FakeHTTP([.reply(Responses.text("all"))])).stream(Data(), apiKey: testKey) { _ in
            Issue.record("no text arrives in parts")
        }.result.get()
        #expect(whole.content.first?["text"] == .string("all"))
    }

    @Test func fieldsAnEventLeavesOutAreReadAsEmptyOrKeptFromBefore() throws {
        func event(_ fields: [String: JSONValue]) -> String { SSE.data(.object(fields)) }
        let lines = SSE.start() + [
            // A text block with no text yet, then a delta that carries none.
            event(["type": .string("content_block_start"), "index": .number(0), "content_block": .object(["type": .string("text")])]),
            event(["type": .string("content_block_delta"), "index": .number(0), "delta": .object(["type": .string("text_delta")])]),
            // A tool block with no id or name, and a delta with no JSON: an empty input.
            event(["type": .string("content_block_start"), "index": .number(1), "content_block": .object(["type": .string("tool_use")])]),
            event(["type": .string("content_block_delta"), "index": .number(1), "delta": .object(["type": .string("input_json_delta")])]),
            // A block start with no block is kept as it came.
            event(["type": .string("content_block_start"), "index": .number(2)]),
        ] + SSE.end("max_tokens", output: 9) + [
            // A later delta with neither a stop reason nor usage keeps both.
            event(["type": .string("message_delta"), "delta": .object([:])]),
        ]
        let (texts, result) = Self.read(lines)
        #expect(texts.isEmpty)
        let response = try result.get()
        #expect(response.stopReason == "max_tokens" && response.usage.outputTokens == 9)
        #expect(response.content == [
            .object(["type": .string("text"), "text": .string("")]),
            .object(["type": .string("tool_use"), "id": .string(""), "name": .string(""), "input": .object([:])]),
            .null,
        ])
        // A delta with no delta at all fits no block.
        let bare = event(["type": .string("content_block_delta"), "index": .number(0)])
        #expect(throws: MessagesStream.Failure.self) {
            var stream = MessagesStream()
            for line in SSE.start() + SSE.textBlock(0, []) + [bare] { _ = try stream.read(line) }
        }
    }

}
