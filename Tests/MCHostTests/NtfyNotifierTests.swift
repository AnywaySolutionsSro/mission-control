import Foundation
import Testing
@testable import MCHost

private struct PostedRequest: Sendable {
    let url: URL
    let body: Data
    let headers: [String: String]
}

private final class RecordingPoster: HTTPPosting, @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [PostedRequest] = []
    private let result: Result<Int, any Error>

    init(result: Result<Int, any Error> = .success(200)) { self.result = result }

    var posted: [PostedRequest] { lock.withLock { requests } }

    func post(_ url: URL, body: Data, headers: [String: String]) async throws -> Int {
        lock.withLock { requests.append(PostedRequest(url: url, body: body, headers: headers)) }
        return try result.get()
    }
}

private final class LogBox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    var lines: [String] { lock.withLock { items } }
    func append(_ line: String) { lock.withLock { items.append(line) } }
}

private struct Boom: Error {}

private let topic = "mc-abcdefghijklmnopqrstuvwxyz234567"

private func makeConfig(
    server: String = "https://ntfy.example.com",
    topic: String = topic,
    enabled: Bool = true
) -> NtfyConfig {
    NtfyConfig(server: URL(string: server)!, topic: topic, enabled: enabled)
}

@Suite struct NtfyConfigTests {
    @Test func defaultServerIsNtfySh() {
        #expect(NtfyConfig(topic: topic).server.absoluteString == "https://ntfy.sh")
        #expect(NtfyConfig(topic: topic).enabled)
    }

    @Test func generatedTopicsMatchPatternAndAreUnique() {
        var seen = Set<String>()
        for _ in 0..<1000 {
            let config = NtfyConfig.generate()
            #expect(config.topic.wholeMatch(of: /mc-[a-z2-7]{32}/) != nil)
            #expect(config.server.absoluteString == "https://ntfy.sh")
            seen.insert(config.topic)
        }
        #expect(seen.count == 1000)
    }

    @Test func failedSystemRandomFallsBackToSecureGenerator() {
        let config = NtfyConfig.generate(fill: { _ in -1 })
        #expect(config.topic.wholeMatch(of: /mc-[a-z2-7]{32}/) != nil)
    }

    @Test func fillEncodesBytesAsBase32() {
        let zero = NtfyConfig.generate(fill: { buffer in
            buffer.initializeMemory(as: UInt8.self, repeating: 0)
            return 0
        })
        #expect(zero.topic == "mc-" + String(repeating: "a", count: 32))
        let full = NtfyConfig.generate(fill: { buffer in
            buffer.initializeMemory(as: UInt8.self, repeating: 0xFF)
            return 0
        })
        #expect(full.topic == "mc-" + String(repeating: "7", count: 32))
    }

    @Test func codableRoundTrip() throws {
        let config = makeConfig()
        let data = try JSONEncoder().encode(config)
        #expect(try JSONDecoder().decode(NtfyConfig.self, from: data) == config)
    }

    @Test(arguments: [
        "https://ntfy.sh",
        "https://ntfy.example.com:8443",
        "http://localhost:8080",
        "http://127.0.0.1",
    ])
    func acceptsSafeServers(_ server: String) {
        #expect(makeConfig(server: server).isValid)
    }

    @Test(arguments: [
        "http://ntfy.sh",
        "ftp://localhost",
        "https:///nohost",
        "file:///tmp/x",
        "https://user:pw@ntfy.sh",
        "https://ntfy.sh/path",
        "https://ntfy.sh?x=1",
    ])
    func rejectsUnsafeServers(_ server: String) {
        #expect(!makeConfig(server: server).isValid)
    }

    @Test(arguments: ["", "a/b", "a b", "a?b", "a#b", "..", String(repeating: "a", count: 65), "tòpic"])
    func rejectsUnsafeTopics(_ topic: String) {
        #expect(!makeConfig(topic: topic).isValid)
    }
}

@Suite struct NtfyNotifierTests {
    private func notifier(
        _ config: NtfyConfig = makeConfig(),
        _ poster: RecordingPoster,
        _ log: LogBox
    ) -> NtfyNotifier {
        NtfyNotifier(config: config, http: poster, log: { log.append($0) })
    }

    @Test func postsToServerSlashTopicWithTitleHeader() async {
        let poster = RecordingPoster()
        let log = LogBox()
        await notifier(makeConfig(), poster, log).notify(headline: "Approve needed")
        let request = poster.posted.first
        #expect(poster.posted.count == 1)
        #expect(request?.url.absoluteString == "https://ntfy.example.com/\(topic)")
        #expect(request?.headers == ["Title": "AI Mission Control"])
        #expect(request.map { String(decoding: $0.body, as: UTF8.self) } == "Approve needed")
        #expect(log.lines.isEmpty)
    }

    @Test func trailingSlashServerStillYieldsSingleSlash() async {
        let poster = RecordingPoster()
        await notifier(makeConfig(server: "https://ntfy.example.com/"), poster, LogBox())
            .notify(headline: "x")
        #expect(poster.posted.first?.url.absoluteString == "https://ntfy.example.com/\(topic)")
    }

    @Test func hugeAnsiHeadlineIsSanitisedAndTruncated() async {
        let poster = RecordingPoster()
        let huge = "\u{1B}[31m" + String(repeating: "A", count: 5_000_000) + "\u{1B}[0m"
        await notifier(makeConfig(), poster, LogBox()).notify(headline: huge)
        let text = String(decoding: poster.posted.first?.body ?? Data(), as: UTF8.self)
        #expect(text.count <= 120)
        #expect(!text.contains("\u{1B}"))
        #expect(text.hasSuffix("…"))
    }

    @Test func emptyHeadlineAfterSanitisingSendsNothing() async {
        let poster = RecordingPoster()
        let log = LogBox()
        await notifier(makeConfig(), poster, log).notify(headline: "\u{1B}[31m \u{7} ")
        #expect(poster.posted.isEmpty)
        #expect(log.lines.count == 1)
    }

    @Test func disabledConfigSendsNothing() async {
        let poster = RecordingPoster()
        let log = LogBox()
        await notifier(makeConfig(enabled: false), poster, log).notify(headline: "hi")
        #expect(poster.posted.isEmpty)
        #expect(log.lines.isEmpty)
    }

    @Test func invalidConfigSendsNothingAndLogsOnce() async {
        let poster = RecordingPoster()
        let log = LogBox()
        await notifier(makeConfig(server: "http://ntfy.sh"), poster, log).notify(headline: "hi")
        #expect(poster.posted.isEmpty)
        #expect(log.lines.count == 1)
        #expect(!log.lines.joined().contains(topic))
    }

    @Test func non2xxIsLoggedOnceWithoutTopic() async {
        let poster = RecordingPoster(result: .success(500))
        let log = LogBox()
        await notifier(makeConfig(), poster, log).notify(headline: "hi")
        #expect(log.lines.count == 1)
        let line = log.lines.joined()
        #expect(line.contains("500"))
        #expect(line.contains("ntfy.example.com"))
        #expect(!line.contains(topic))
        #expect(!line.contains("https://"))
    }

    @Test func redirectStatusIsLogged() async {
        let log = LogBox()
        await notifier(makeConfig(), RecordingPoster(result: .success(301)), log).notify(headline: "hi")
        #expect(log.lines.count == 1)
    }

    @Test func throwIsLoggedOnceWithoutTopic() async {
        let log = LogBox()
        await notifier(makeConfig(), RecordingPoster(result: .failure(Boom())), log).notify(headline: "hi")
        #expect(log.lines.count == 1)
        #expect(!log.lines.joined().contains(topic))
    }

    @Test func successStatusesAreSilent() async {
        for status in [200, 204, 299] {
            let log = LogBox()
            await notifier(makeConfig(), RecordingPoster(result: .success(status)), log).notify(headline: "hi")
            #expect(log.lines.isEmpty)
        }
    }
}

private final class StubProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) -> (URLResponse, Data)?)?
    nonisolated(unsafe) static var seen: URLRequest?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.seen = request
        guard let (response, data) = Self.handler?(request) else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite(.serialized) struct URLSessionPosterTests {
    private let url = URL(string: "https://ntfy.example.com/\(topic)")!

    private func poster() -> URLSessionPoster {
        let configuration = URLSessionPoster.makeConfiguration()
        configuration.protocolClasses = [StubProtocol.self]
        return URLSessionPoster(configuration: configuration)
    }

    @Test func configurationIsEphemeralWithNoCookiesOrCache() {
        let configuration = URLSessionPoster.makeConfiguration()
        #expect(configuration.timeoutIntervalForRequest == 10)
        #expect(configuration.timeoutIntervalForResource == 10)
        #expect(configuration.httpCookieStorage == nil)
        #expect(!configuration.httpShouldSetCookies)
        #expect(configuration.urlCache == nil)
        #expect(configuration.requestCachePolicy == .reloadIgnoringLocalAndRemoteCacheData)
        #expect(configuration.urlCredentialStorage == nil)
    }

    @Test func postsBodyAndHeadersAndReturnsStatus() async throws {
        StubProtocol.handler = { request in
            (HTTPURLResponse(url: request.url!, statusCode: 202, httpVersion: nil, headerFields: nil)!, Data())
        }
        let status = try await poster().post(url, body: Data("hello".utf8), headers: ["Title": "Mission Control"])
        #expect(status == 202)
        #expect(StubProtocol.seen?.httpMethod == "POST")
        #expect(StubProtocol.seen?.value(forHTTPHeaderField: "Title") == "Mission Control")
    }

    @Test func nonHTTPResponseThrows() async {
        StubProtocol.handler = { request in
            (URLResponse(url: request.url!, mimeType: nil, expectedContentLength: 0, textEncodingName: nil), Data())
        }
        await #expect(throws: (any Error).self) {
            _ = try await poster().post(url, body: Data(), headers: [:])
        }
    }

    @Test func transportFailureThrows() async {
        StubProtocol.handler = { _ in nil }
        await #expect(throws: (any Error).self) {
            _ = try await poster().post(url, body: Data(), headers: [:])
        }
    }

    @Test func defaultInitializerBuilds() {
        _ = URLSessionPoster()
    }
}
