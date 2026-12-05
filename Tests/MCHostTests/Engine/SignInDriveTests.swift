import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// R1-auth on structured sessions: sign-in links found in what the agent wrote lately,
/// kept while the session listens on the callback port, and told with its ports.
@Suite struct SignInDriveTests {
    static func url(_ port: Int, host: String = "localhost") -> String {
        "https://auth.example.com/authorize?client_id=x&redirect_uri=http%3A%2F%2F\(host)%3A\(port)%2Fcallback%3Fstate%3Dabc"
    }

    static func port(_ number: Int, _ session: String) -> SessionPort {
        SessionPort(sessionId: session, port: number, processName: "node", address: .loopbackV4)
    }

    static func call(_ summary: String, detail: String? = nil) -> TimelineItem {
        let call = ToolCall(toolUseId: "t-1", name: "Bash", summary: summary, detail: detail, status: .running, durationMs: nil)
        return TimelineItem(id: "t-1", at: Date(timeIntervalSince1970: 0), kind: .toolCall(call))
    }

    @Test func aCommandOutputDeltaWithACallbackYieldsALinkForThatPort() async throws {
        let h = try await EngineHarness(scripts: DriveScripts.idle)
        defer { h.cleanup() }
        let id = try await h.start()
        // A URL streamed in two pieces is whole again.
        let link = Self.url(8976)
        let cut = link.index(link.startIndex, offsetBy: 30)
        await h.engine.handle(.textDelta(itemId: "t-1", text: "Open this to sign in: " + link[..<cut]), from: id)
        await h.engine.handle(.textDelta(itemId: "t-1", text: String(link[cut...]) + "\n"), from: id)
        let links = await h.engine.signInLinks(sessionId: id, ports: [Self.port(8976, id)])
        #expect(links == [try #require(SignInLink(sessionId: id, url: link))])
        // Without a listening port on the callback, there is none.
        #expect(await h.engine.signInLinks(sessionId: id, ports: [Self.port(9000, id)]).isEmpty)
        #expect(await h.engine.signInLinks(sessionId: id, ports: []).isEmpty)
    }

    @Test func linksInItemsAreFoundNewestFirstAndForeignOnesNever() async throws {
        let h = try await EngineHarness(scripts: DriveScripts.idle)
        defer { h.cleanup() }
        let id = try await h.start()
        let at = Date(timeIntervalSince1970: 0)
        await h.engine.handle(.item(Self.call("first: \(Self.url(40000))")), from: id)
        // A tool's output (a fetched page, a file) is never read for links.
        await h.engine.handle(.item(Self.call("curl", detail: "page: \(Self.url(42000))")), from: id)
        await h.engine.handle(.item(TimelineItem(id: "a-1", at: at, kind: .assistantText(text: "now: \(Self.url(54321))"))), from: id)
        await h.engine.handle(.item(TimelineItem(id: "n-1", at: at, kind: .notice(text: Self.url(41000)))), from: id)
        await h.engine.handle(.item(Self.call("foreign: \(Self.url(5000, host: "evil.example.com"))")), from: id)
        let ports = [40000, 41000, 42000, 54321, 5000].map { Self.port($0, id) }
        #expect(await h.engine.signInLinks(sessionId: id, ports: ports).map(\.port) == [54321, 40000])
        // Only text is kept: another event adds nothing.
        await h.engine.noteOutput(.turnStarted(id: nil), of: id)
        await h.engine.noteOutput(.textDelta(itemId: "x", text: "\n"), of: "quiet")
        #expect(await h.engine.signInLinks(sessionId: "quiet", ports: ports).isEmpty)
        // Another session's output is not this one's.
        #expect(await h.engine.signInLinks(sessionId: "other", ports: ports).isEmpty)
    }

    /// Links on ports the session does not listen on never use up the cap.
    @Test func linksOnOtherPortsDoNotCrowdOutTheListenedOne() async throws {
        let h = try await EngineHarness(scripts: DriveScripts.idle)
        defer { h.cleanup() }
        let id = try await h.start()
        await h.engine.handle(.textDelta(itemId: "a-1", text: "sign in: \(Self.url(8976))\n"), from: id)
        for port in 30001...30008 {
            await h.engine.handle(.textDelta(itemId: "a-1", text: "old: \(Self.url(port))\n"), from: id)
        }
        await h.engine.handle(.textDelta(itemId: "a-1", text: "again: \(Self.url(8976))\n"), from: id)
        #expect(await h.engine.signInLinks(sessionId: id, ports: [Self.port(8976, id)]).map(\.port) == [8976])
        let many = (30001...30008).map { Self.port($0, id) }
        #expect(await h.engine.signInLinks(sessionId: id, ports: many).map(\.port) == [30008, 30007, 30006, 30005])
    }

    @Test func aRemovedSessionForgetsItsOutput() async throws {
        let h = try await EngineHarness(scripts: DriveScripts.idle)
        defer { h.cleanup() }
        let id = try await h.start()
        await h.engine.handle(.textDelta(itemId: "t-1", text: Self.url(8976)), from: id)
        await h.engine.forgetDrive(of: id)
        #expect(await h.engine.signInLinks(sessionId: id, ports: [Self.port(8976, id)]).isEmpty)
    }

    @Test func theWatcherTellsLinksWithPortsAndOnlyWhenTheyChange() async throws {
        let scanner = FakePortScanner()
        scanner.set("s-1", [Self.port(54321, "s-1")])
        let found = Mutex<[SignInLink]>([try #require(SignInLink(sessionId: "s-1", url: Self.url(54321)))])
        let watcher = PortWatcher(
            scanner: scanner, resolve: { "mc-" + $0 },
            signIns: { _, _, _ in found.withLock { $0 } },
            interval: .milliseconds(10))
        let client = SentPorts()
        let id = UUID()
        await watcher.watch("s-1", client: id, send: client.send)
        #expect(await client.waitFor(2))
        #expect(client.all.last == .signInLinks(sessionId: "s-1", links: found.withLock { $0 }))
        #expect(await eventually { scanner.scans.count >= 3 })
        #expect(client.all.count == 2)
        // Signed in: the session stops listening and the page is gone.
        scanner.set("s-1", [])
        found.withLock { $0 = [] }
        #expect(await client.waitFor(4))
        #expect(Array(client.all.suffix(2)) == [.ports(sessionId: "s-1", ports: []), .signInLinks(sessionId: "s-1", links: [])])
        await stopWatching(watcher, [id])
        #expect(await eventually { await !watcher.isRunning })
    }
}

@Suite struct RecentOutputTests {
    @Test func keepsTheNewestTextUpToTheLimit() {
        var output = RecentOutput()
        #expect(output.text().isEmpty)
        output.append("abc")
        output.append("def")
        #expect(output.text() == "abcdef")
        #expect(output.text(maxBytes: 4) == "cdef")
        #expect(output.text(maxBytes: 0).isEmpty)
        #expect(output.text(maxBytes: -1).isEmpty)
        #expect(output.text(maxBytes: Int.max) == "abcdef")
    }

    @Test func neverCutsInsideAScalar() {
        var output = RecentOutput()
        // "é" is two bytes, "👍" four: a cut inside either moves on to the next whole one.
        output.append("x\u{E9}👍y")
        #expect(output.text(maxBytes: 6) == "👍y")
        #expect(output.text(maxBytes: 4) == "y")
        #expect(output.text(maxBytes: 7) == "\u{E9}👍y")
        // A combining mark may start the text: it is a whole scalar.
        output.append("e\u{301}")
        #expect(output.text(maxBytes: 2) == "\u{301}")
    }

    @Test func staysBoundedAndKeepsTheEnd() {
        var output = RecentOutput()
        let huge = String(repeating: "a", count: 3 * RecentOutput.capacity) + "END"
        output.append(huge)
        #expect(output.text(maxBytes: .max).utf8.count == RecentOutput.capacity)
        #expect(output.text().hasSuffix("aEND"))
        for _ in 0..<(5 * RecentOutput.capacity / 1_000) {
            output.append(String(repeating: "b", count: 999) + "\n")
        }
        output.append("tail")
        let kept = output.text(maxBytes: .max)
        #expect(kept.utf8.count <= 2 * RecentOutput.capacity)
        #expect(kept.utf8.count >= RecentOutput.capacity)
        #expect(kept.hasSuffix("\ntail"))
    }

    /// Appending many small pieces copies no more than was appended: a copy of the kept text
    /// per append would copy about `capacity` bytes each time.
    @Test func manySmallPiecesAreCopiedLinearly() {
        var output = RecentOutput()
        let pieces = 3 * RecentOutput.capacity
        for _ in 0..<pieces { output.append("xy") }
        #expect(output.trimmedCopies > 0)
        #expect(output.trimmedCopies <= 2 * pieces)
        #expect(output.text(maxBytes: .max).utf8.count <= 2 * RecentOutput.capacity)
    }
}
