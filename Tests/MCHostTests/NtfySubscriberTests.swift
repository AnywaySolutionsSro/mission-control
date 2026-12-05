import Foundation
import Synchronization
import Testing
@testable import MCHost

private let replyTopic = "mc-replyreplyreplyreplyreplyreply22"

private func line(
    id: String = "msg1", event: String = "message", topic: String = replyTopic, message: String? = "hello"
) -> String {
    var fields = [#""id":"\#(id)""#, #""time":1800000000"#, #""event":"\#(event)""#, #""topic":"\#(topic)""#]
    if let message { fields.append(#""message":"\#(message)""#) }
    return "{" + fields.joined(separator: ",") + "}\n"
}

@Suite struct NtfyLineReaderTests {
    private func lines(_ text: [UInt8]) -> [String] {
        var reader = NtfyLineReader()
        return text.compactMap { reader.feed($0) }.map { String(decoding: $0, as: UTF8.self) }
    }

    @Test func splitsOnNewlinesAndKeepsTheRestForLater() {
        #expect(lines(Array("one\ntwo\n\nthr".utf8)) == ["one", "two", ""])
    }

    @Test func aLineAtTheCapIsKeptAndALongerOneIsDroppedWhole() {
        let fits = [UInt8](repeating: UInt8(ascii: "a"), count: NtfyLineReader.maxLineBytes)
        let tooLong = fits + [UInt8(ascii: "b")]
        let newline = UInt8(ascii: "\n")
        let output = lines(fits + [newline] + tooLong + [newline] + Array("after\n".utf8))
        #expect(output.count == 2)
        #expect(output.first?.utf8.count == NtfyLineReader.maxLineBytes)
        #expect(output.last == "after")
    }

    @Test func anEndlessLineNeverGrowsTheBuffer() {
        var reader = NtfyLineReader()
        for _ in 0..<2_000_000 {
            #expect(reader.feed(UInt8(ascii: "x")) == nil)
        }
        #expect(reader.feed(UInt8(ascii: "\n")) == nil)
        #expect(reader.feed(UInt8(ascii: "\n")) == [])
    }
}

@Suite struct NtfyReplyParserTests {
    private func parse(_ text: String) -> NtfyReply? {
        NtfyReply.parse(Array(text.utf8), topic: replyTopic)
    }

    @Test func aMessageOnTheReplyTopicParses() {
        #expect(parse(line(id: "Ab12", message: "tok")) == NtfyReply(id: "Ab12", message: "tok"))
        // Fields ntfy adds are ignored.
        let rich = #"{"id":"x1","time":1,"expires":2,"event":"message","topic":"\#(replyTopic)","message":"m","title":"t","priority":5,"tags":["a"]}"#
        #expect(parse(rich) == NtfyReply(id: "x1", message: "m"))
    }

    @Test(arguments: ["open", "keepalive", "poll_request", "message_delete", "message_clear", "MESSAGE", ""])
    func otherEventsAreIgnored(_ event: String) {
        #expect(parse(line(event: event)) == nil)
    }

    @Test func otherTopicsAndMissingFieldsAreIgnored() {
        #expect(parse(line(topic: "someone-else")) == nil)
        #expect(parse(line(topic: replyTopic + ",other")) == nil)
        #expect(parse(line(message: nil)) == nil)
        #expect(parse(#"{"event":"message","topic":"\#(replyTopic)","message":"m"}"#) == nil)
    }

    @Test(arguments: [
        "", "not json", "{", "[]", "null", "42", #""message""#, #"{"id":1,"event":"message"}"#,
        #"{"id":"a","event":"message","topic":"t","message":{"nested":true}}"#,
        #"{"id":"a","event":"message","topic":["x"],"message":"m"}"#,
        "\u{0}\u{1}\u{2}", String(repeating: "[", count: 3_000),
    ])
    func hostileLinesAreIgnored(_ text: String) {
        #expect(parse(text) == nil)
    }

    @Test func invalidUTF8IsIgnored() {
        #expect(NtfyReply.parse([0xFF, 0xFE, 0x7B, 0x7D], topic: replyTopic) == nil)
    }

    @Test func oversizedMessagesAndUnsafeIdsAreIgnored() {
        #expect(parse(line(message: String(repeating: "a", count: PhoneTokenSigner.maxTokenBytes))) != nil)
        #expect(parse(line(message: String(repeating: "a", count: PhoneTokenSigner.maxTokenBytes + 1))) == nil)
        for id in ["", "a b", "a&since=all", "../x", "é", String(repeating: "a", count: 33)] {
            #expect(parse(line(id: id)) == nil, "id \(id)")
            #expect(!NtfyReply.isSafeID(id))
        }
        #expect(NtfyReply.isSafeID("azAZ09"))
    }
}

/// A stream that plays one scripted connection per call.
final class ScriptedStream: NtfyStreaming, Sendable {
    enum Connection: Sendable {
        /// Delivers the text, then the server closes.
        case text(String)
        /// Delivers the text, then the connection breaks.
        case broken(String)
        /// Stays open until the reading task is cancelled.
        case open
    }

    struct Dropped: Error {}

    private let script: Mutex<[Connection]>
    private let seen = Mutex<[URL]>([])

    init(_ script: [Connection]) {
        self.script = Mutex(script)
    }

    var urls: [URL] { seen.withLock { $0 } }

    func read(_ url: URL, onByte: (UInt8) async -> Void) async throws {
        seen.withLock { $0.append(url) }
        let next = script.withLock { $0.isEmpty ? Connection.open : $0.removeFirst() }
        switch next {
        case .text(let text):
            for byte in text.utf8 { await onByte(byte) }
        case .broken(let text):
            for byte in text.utf8 { await onByte(byte) }
            throw Dropped()
        case .open:
            try await Task.sleep(for: .seconds(3_600))
        }
    }
}

/// Records each backoff and ends the loop after `limit` sleeps.
final class BackoffRecorder: Sendable {
    private let recorded = Mutex<[Duration]>([])
    private let limit: Int

    init(limit: Int) {
        self.limit = limit
    }

    var durations: [Duration] { recorded.withLock { $0 } }

    func sleep(_ duration: Duration) async throws {
        let count = recorded.withLock {
            $0.append(duration)
            return $0.count
        }
        if count >= limit { throw CancellationError() }
    }
}

final class PhoneLog: Sendable {
    private let items = Mutex<[String]>([])
    var all: [String] { items.withLock { $0 } }
    func append(_ line: String) { items.withLock { $0.append(line) } }
}

@Suite(.timeLimit(.minutes(1))) struct NtfySubscriberTests {
    private func subscriber(_ stream: ScriptedStream, _ backoff: BackoffRecorder, _ log: PhoneLog) -> NtfySubscriber {
        NtfySubscriber(
            server: URL(string: "https://ntfy.example.com")!, host: "ntfy.example.com", topic: replyTopic,
            stream: stream, clock: { Date(timeIntervalSince1970: 1_800_000_000) },
            sleep: { try await backoff.sleep($0) }, log: { log.append($0) })
    }

    @Test func theFirstRequestAsksOnlyForMessagesFromNowOn() async {
        let stream = ScriptedStream([.text("")])
        let backoff = BackoffRecorder(limit: 1)
        await subscriber(stream, backoff, PhoneLog()).run { _ in }
        #expect(stream.urls.map(\.absoluteString) == ["https://ntfy.example.com/\(replyTopic)/json?since=1800000000"])
    }

    @Test func deliversRepliesAndIgnoresEverythingElseOnTheStream() async {
        let huge = String(repeating: "x", count: 100_000) + "\n"
        let stream = ScriptedStream([.text(
            line(id: "open1", event: "open", message: nil)
                + line(id: "ka1", event: "keepalive", message: nil)
                + line(id: "m1", message: "first")
                + "garbage\n" + huge + "\n"
                + line(id: "m2", topic: "other", message: "not ours")
                + line(id: "m3", message: "second")
                + String(line(id: "m4", message: "cut off without a newline").dropLast())
        )])
        let got = PhoneLog()
        let log = PhoneLog()
        await subscriber(stream, BackoffRecorder(limit: 1), log).run { got.append($0) }
        #expect(got.all == ["first", "second"])
        #expect(log.all.isEmpty)
    }

    @Test func reconnectsWithBackoffAndResumesAfterTheLastReply() async {
        let stream = ScriptedStream([
            .broken(line(id: "m1", message: "one")),
            .text(""),
            .broken(""),
            .broken(""),
            .text(line(id: "m2", message: "two")),
            .broken(""),
        ])
        let backoff = BackoffRecorder(limit: 6)
        let got = PhoneLog()
        let log = PhoneLog()
        await subscriber(stream, backoff, log).run { got.append($0) }
        #expect(got.all == ["one", "two"])
        let since = stream.urls.map { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems?.first?.value }
        #expect(since == ["1800000000", "m1", "m1", "m1", "m1", "m2"])
        // Bytes on a connection reset the backoff; silence and failures lengthen it.
        #expect(backoff.durations == [.seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(1), .seconds(2)])
        // One line per outage, with the host and never the topic.
        #expect(log.all == [
            "ntfy: reply stream from ntfy.example.com failed, retrying",
            "ntfy: reply stream from ntfy.example.com failed, retrying",
        ])
        #expect(!log.all.joined().contains(replyTopic))
    }

    @Test func theBackoffStopsGrowingAtAMinute() async {
        let stream = ScriptedStream(Array(repeating: .broken(""), count: 10))
        let backoff = BackoffRecorder(limit: 10)
        let log = PhoneLog()
        await subscriber(stream, backoff, log).run { _ in }
        #expect(backoff.durations.suffix(4) == [.seconds(60), .seconds(60), .seconds(60), .seconds(60)])
        #expect(backoff.durations.prefix(6) == [.seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(15), .seconds(30)])
        #expect(log.all.count == 1)
    }

    @Test func cancellingAnOpenConnectionEndsQuietly() async {
        let stream = ScriptedStream([.open])
        let backoff = BackoffRecorder(limit: 100)
        let log = PhoneLog()
        let subscriber = subscriber(stream, backoff, log)
        let running = Task { await subscriber.run { _ in } }
        #expect(await eventually { stream.urls.count == 1 })
        running.cancel()
        await running.value
        #expect(backoff.durations.isEmpty)
        #expect(log.all.isEmpty)
    }
}

// MARK: - The real stream, against a stubbed URL loader

private final class StreamStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) -> (URLResponse, Data)?)?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let (response, data) = Self.handler?(request) else {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite(.serialized) struct URLSessionNtfyStreamTests {
    private let url = URL(string: "https://ntfy.example.com/\(replyTopic)/json?since=1")!

    private func stream() -> URLSessionNtfyStream {
        let configuration = URLSessionNtfyStream.makeConfiguration()
        configuration.protocolClasses = [StreamStub.self]
        return URLSessionNtfyStream(configuration: configuration)
    }

    private func read(status: Int, body: String) async throws -> String {
        StreamStub.handler = { request in
            (HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
        }
        var bytes: [UInt8] = []
        try await stream().read(url) { bytes.append($0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    @Test func configurationIsEphemeralAndOutlastsKeepalives() {
        let configuration = URLSessionNtfyStream.makeConfiguration()
        #expect(configuration.timeoutIntervalForRequest == 120)
        #expect(configuration.timeoutIntervalForResource == 86_400)
        #expect(configuration.httpCookieStorage == nil)
        #expect(configuration.urlCache == nil)
        #expect(configuration.urlCredentialStorage == nil)
    }

    @Test func deliversTheBodyByteByByte() async throws {
        #expect(try await read(status: 200, body: "a\nbc\n") == "a\nbc\n")
    }

    @Test(arguments: [201, 301, 401, 404, 429, 500])
    func anythingBut200Throws(_ status: Int) async {
        await #expect(throws: URLSessionNtfyStream.BadStatus(code: status)) {
            _ = try await read(status: status, body: "ignored")
        }
    }

    @Test func aNonHTTPResponseThrows() async {
        StreamStub.handler = { request in
            (URLResponse(url: request.url!, mimeType: nil, expectedContentLength: 0, textEncodingName: nil), Data())
        }
        await #expect(throws: URLSessionNtfyStream.BadStatus(code: 0)) {
            try await stream().read(url) { _ in }
        }
    }

    @Test func aTransportFailureThrows() async {
        StreamStub.handler = { _ in nil }
        await #expect(throws: (any Error).self) {
            try await stream().read(url) { _ in }
        }
    }

    @Test func defaultInitializerBuilds() {
        _ = URLSessionNtfyStream()
    }
}
