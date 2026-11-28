import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// R1-auth on the host: sign-in links found on a session's screen and in its messages,
/// kept while it listens on the callback port, and told with its ports.
struct SignInHostTests {
    static func url(_ port: Int, host: String = "localhost") -> String {
        "https://auth.example.com/authorize?client_id=x&redirect_uri=http%3A%2F%2F\(host)%3A\(port)%2Fcallback"
    }

    static func port(_ number: Int, _ session: String = "s-1") -> SessionPort {
        SessionPort(sessionId: session, port: number, processName: "node", address: .loopbackV4)
    }

    @Test func linksOnTheScreenWhoseCallbackTheSessionListensOn() async throws {
        let screen = "Authenticate: \(Self.url(54321))\nold: \(Self.url(40000))\nforeign: \(Self.url(5000, host: "evil.example.com"))"
        let harness = try EngineHarness(respond: { args in
            let text = args.contains("capture-pane") && args.contains("-J") ? screen : ""
            return ProcessResult(status: 0, stdout: Data(text.utf8), stderr: Data())
        })
        defer { harness.cleanup() }
        try harness.addSession()
        // No listening port: the screen is not even read.
        #expect(await harness.engine.signInLinks(sessionId: "s-1", tmuxName: "mc-demo", ports: []).isEmpty)
        #expect(!harness.runner.calls.contains { $0.contains("capture-pane") })
        let links = await harness.engine.signInLinks(
            sessionId: "s-1", tmuxName: "mc-demo", ports: [Self.port(54321), Self.port(5000)])
        #expect(links.map(\.port) == [54321])
        #expect(links.first?.sessionId == "s-1")
    }

    @Test func aLinkTheAgentWrappedIsJoinedAtThePanesWidth() async throws {
        let url = Self.url(54321) + "&state=abcdef"
        let width = 60
        let lines = stride(from: 0, to: url.count, by: width).map { start -> String in
            let from = url.index(url.startIndex, offsetBy: start)
            return String(url[from..<(url.index(from, offsetBy: width, limitedBy: url.endIndex) ?? url.endIndex)])
        }
        let screen = "  Use the URL below\n" + lines.joined(separator: "\n") + "\n  Esc to go back"
        let harness = try EngineHarness(respond: { args in
            let text = args.contains("display-message") ? "\(width)\n" : args.contains("capture-pane") ? screen : ""
            return ProcessResult(status: 0, stdout: Data(text.utf8), stderr: Data())
        })
        defer { harness.cleanup() }
        try harness.addSession()
        let links = await harness.engine.signInLinks(sessionId: "s-1", tmuxName: "mc-demo", ports: [Self.port(54321)])
        #expect(links.map(\.url) == [url])
    }

    @Test func aScreenThatCannotBeReadFindsNothing() async throws {
        let harness = try EngineHarness(respond: { _ in ProcessResult(status: 1, stdout: Data(), stderr: Data("no".utf8)) })
        defer { harness.cleanup() }
        #expect(await harness.engine.signInLinks(sessionId: "nope", tmuxName: "mc-x", ports: [Self.port(54321)]).isEmpty)
    }

    @Test func linksInTheLatestMessages() async throws {
        let dir = try TranscriptDir()
        let timeline = TimelineService(
            roots: [.claude: dir.root], locate: { _ in dir.transcript }, makeParser: { _ in HostEngineMentionTests.AssistantLines() },
            sleep: { _ in try await Task.sleep(for: .seconds(3_600)) }, log: { _ in })
        let harness = try EngineHarness(timeline: timeline)
        defer {
            harness.cleanup()
            dir.cleanup()
        }
        try harness.addSession()
        try dir.append("a Open \(Self.url(1455)) to sign in\n")
        let links = await harness.engine.signInLinks(sessionId: "s-1", tmuxName: "mc-demo", ports: [Self.port(1455)])
        #expect(links.map(\.port) == [1455])
    }

    @Test func theWatcherTellsLinksWithPortsAndOnlyWhenTheyChange() async throws {
        let scanner = FakePortScanner()
        scanner.set("s-1", [Self.port(54321)])
        let found = Mutex<[SignInLink]>([try #require(SignInLink(sessionId: "s-1", url: Self.url(54321)))])
        let watcher = PortWatcher(
            scanner: scanner, resolve: { "mc-" + $0 },
            signIns: { _, _, _ in found.withLock { $0 } },
            interval: .milliseconds(10))
        let client = SentPorts()
        await watcher.watch("s-1", client: UUID(), send: client.send)
        #expect(await client.waitFor(2))
        #expect(client.all.last == .signInLinks(sessionId: "s-1", links: found.withLock { $0 }))
        #expect(await eventually { scanner.scans.count >= 3 })
        #expect(client.all.count == 2)
        // Signed in: the session stops listening and the page is gone.
        scanner.set("s-1", [])
        found.withLock { $0 = [] }
        #expect(await client.waitFor(4))
        #expect(Array(client.all.suffix(2)) == [.ports(sessionId: "s-1", ports: []), .signInLinks(sessionId: "s-1", links: [])])
        // A second watcher gets the cached result, with no links to tell.
        let late = SentPorts()
        await watcher.watch("s-1", client: UUID(), send: late.send)
        #expect(late.all == [.ports(sessionId: "s-1", ports: [])])
    }
}
