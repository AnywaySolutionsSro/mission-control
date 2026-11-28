import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

private final class Lines: Sendable {
    private let lines = Mutex<[String]>([])
    var all: [String] { lines.withLock { $0 } }
    func append(_ line: String) { lines.withLock { $0.append(line) } }
}

/// A pane whose screen the test sets; Down and Enter move a trust dialog along.
private final class FakePane: Sendable {
    private let screen = Mutex(DialogScreens.prompt)

    func show(_ text: String) { screen.withLock { $0 = text } }

    var respond: @Sendable ([String]) -> ProcessResult {
        { [self] args in
            switch (args.first, args.last) {
            case ("capture-pane", _):
                return FakeProcessRunner.ok(screen.withLock { $0 })
            case ("send-keys", "Down"):
                show(DialogScreens.trust(selectingYes: true))
            case ("send-keys", "Enter"):
                show(DialogScreens.prompt)
            default:
                break
            }
            return FakeProcessRunner.ok()
        }
    }
}

private func keys(_ h: EngineHarness) -> [String] {
    h.runner.calls.filter { $0.first == "send-keys" }.compactMap(\.last)
}

@Suite struct HostEngineInputTests {
    @Test func multiLineTextIsPastedWithCRLFNormalised() async throws {
        try await withHarness { h in
            let session = try h.addSession()
            #expect(await h.engine.handle(.sendText(sessionId: "s-1", text: "one\r\ntwo\rthree\n")).isEmpty)
            let calls = h.runner.calls
            #expect(calls.count == 3)
            #expect(Array(calls[0].prefix(3)) == ["load-buffer", "-b", calls[0][2]])
            #expect(calls[0].last == "-")
            #expect(h.runner.inputs[0] == Data("one\ntwo\nthree\n".utf8))
            #expect(calls[1] == ["paste-buffer", "-p", "-d", "-b", calls[0][2], "-t", "=\(session.name):"])
            #expect(calls[2] == ["send-keys", "-t", "=\(session.name):", "Enter"])
        }
    }

    @Test(arguments: [
        ("a\r\nb", "a\nb"), ("a\rb", "a\nb"), ("a\r\r\nb", "a\n\nb"), ("\r", "\n"), ("plain", "plain"), ("é\r\n", "é\n"),
    ])
    func lineBreaksAreNormalised(raw: String, expected: String) {
        #expect(HostEngine.normalizeLineBreaks(raw) == expected)
    }

    @Test(arguments: ["a\u{1B}b", "a\u{0}\nb", "\u{7F}\r\n"])
    func otherControlCharactersAreStillRefused(_ text: String) async throws {
        try await withHarness { h in
            try h.addSession()
            #expect(await h.engine.handle(.sendText(sessionId: "s-1", text: text)) == [.error("invalid characters")])
            #expect(h.runner.calls.isEmpty)
        }
    }

    @Test func theCapCountsTheNormalisedText() async throws {
        try await withHarness { h in
            try h.addSession()
            // Each CRLF becomes one byte, so this fits once normalised.
            let text = String(repeating: "\r\n", count: HostEngine.maxTextBytes / 2 + 1)
            #expect(await h.engine.handle(.sendText(sessionId: "s-1", text: text)).isEmpty)
            let over = String(repeating: "\r", count: HostEngine.maxTextBytes + 1)
            #expect(await h.engine.handle(.sendText(sessionId: "s-1", text: over)) == [.error("text too long")])
        }
    }
}

@Suite struct HostEngineDialogTests {
    private static let watching = DialogTiming(pollInterval: .milliseconds(2), launchPolls: 25, stallAfter: 10)

    @Test func theStandardTimingLooksForTwentySeconds() {
        #expect(DialogTiming.standard == DialogTiming(pollInterval: .milliseconds(500), launchPolls: 40, stallAfter: 10))
    }

    /// R1 H4-1: a starting session's trust question is never answered by the host.
    @Test func aStartingSessionsTrustDialogIsLeftToTheUser() async throws {
        let pane = FakePane()
        pane.show(DialogScreens.trust(selectingYes: false))
        let h = try EngineHarness(respond: pane.respond, dialogTiming: Self.watching)
        defer { h.cleanup() }
        let recorder = await h.subscribe()
        #expect(await h.engine.handle(.startSession(projectPath: h.projectPath, prompt: nil)).isEmpty)
        #expect(await recorder.waitFor { $0.contains { $0.updatedSession?.trustPrompt == .folder } })
        #expect(await eventually { h.runner.calls.filter { $0.first == "capture-pane" }.count == Self.watching.launchPolls })
        #expect(keys(h).isEmpty)
    }

    @Test func anUnknownScreenAtLaunchFlagsNothing() async throws {
        let pane = FakePane()
        pane.show("Loading…\n")
        let h = try EngineHarness(respond: pane.respond, dialogTiming: Self.watching)
        defer { h.cleanup() }
        let recorder = await h.subscribe()
        #expect(await h.engine.handle(.startSession(projectPath: h.projectPath, prompt: nil)).isEmpty)
        #expect(await eventually { h.runner.calls.filter { $0.first == "capture-pane" }.count == Self.watching.launchPolls })
        #expect(keys(h).isEmpty)
        #expect(!recorder.events.contains { $0.updatedSession?.needsTerminal == true })
    }

    @Test func theLaunchWatchStopsWhenTheSessionGoes() async throws {
        let pane = FakePane()
        pane.show("Loading…\n")
        let timing = DialogTiming(pollInterval: .milliseconds(5), launchPolls: 10_000, stallAfter: 10)
        let h = try EngineHarness(respond: pane.respond, dialogTiming: timing)
        defer { h.cleanup() }
        #expect(await h.engine.handle(.startSession(projectPath: h.projectPath, prompt: nil)).isEmpty)
        #expect(await eventually { h.runner.calls.contains { $0.first == "capture-pane" } })
        let id = try #require(try h.store.sessions().first?.id)
        #expect(await h.engine.handle(.retire(sessionId: id)).isEmpty)
        try await Task.sleep(for: .milliseconds(30))
        let captures = h.runner.calls.filter { $0.first == "capture-pane" }.count
        try await Task.sleep(for: .milliseconds(60))
        #expect(h.runner.calls.filter { $0.first == "capture-pane" }.count == captures)
    }

    @Test func aStalledSessionOnAnUnknownScreenNeedsTheTerminal() async throws {
        let pane = FakePane()
        pane.show("Some new full-screen prompt\n❯ Maybe\n")
        let h = try EngineHarness(respond: pane.respond)
        defer { h.cleanup() }
        try h.addSession()
        let recorder = await h.subscribe()

        await h.engine.checkStalledSessions()
        #expect(h.runner.calls.isEmpty)

        h.clock.advance(by: 10)
        await h.engine.checkStalledSessions()
        #expect(keys(h).isEmpty)
        #expect(await recorder.waitFor { $0.contains { $0.updatedSession?.needsTerminal == true } })
        let fresh = await h.subscribe()
        #expect(await fresh.waitFor { events in
            events.contains { event in
                if case .snapshot(let sessions, _, _, _) = event { return sessions.first?.needsTerminal == true }
                return false
            }
        })

        // Checking again changes nothing; a hook from the session clears the flag.
        await h.engine.checkStalledSessions()
        #expect(recorder.events.filter { $0.updatedSession?.needsTerminal == true }.count == 1)
        _ = await h.engine.handleHook(h.event(.notification, payload: ["notification_type": .string("other")]))
        #expect(await recorder.waitFor { $0.last?.updatedSession.map { $0.needsTerminal == nil } == true })
    }

    @Test func aStalledSessionThatIsBusyIsLeftAlone() async throws {
        let pane = FakePane()
        let h = try EngineHarness(respond: pane.respond)
        defer { h.cleanup() }
        try h.addSession()
        h.clock.advance(by: 60)
        pane.show("new prompt\n")
        await h.engine.checkStalledSessions()
        #expect(await h.engine.needsTerminal == ["s-1"])
        pane.show(DialogScreens.working)
        await h.engine.checkStalledSessions()
        #expect(await h.engine.needsTerminal.isEmpty)
        #expect(keys(h).isEmpty)
    }

    /// R1 H4-2: a stalled session is only looked at. A known dialog on its screen (which
    /// the agent could have printed) gets no key; the session is flagged for the user.
    @Test(arguments: [DialogScreens.chrome, DialogScreens.resume(selected: "Resume"), DialogScreens.bypass(selectingYes: true)])
    func aStalledSessionOnAKnownDialogIsNotAnswered(screen: String) async throws {
        let pane = FakePane()
        pane.show(screen)
        let h = try EngineHarness(respond: pane.respond)
        defer { h.cleanup() }
        try h.store.upsert(SessionInfo(
            id: "s-1", name: "demo-s1", projectPath: h.projectPath, status: .working, lastActivity: h.clock.now, task: nil,
            permissionMode: .bypass))
        h.clock.advance(by: 60)
        await h.engine.checkStalledSessions()
        #expect(keys(h).isEmpty)
        #expect(await h.engine.needsTerminal == ["s-1"])
    }

    @Test func onlyWorkingSessionsWithoutRecentActivityAreChecked() async throws {
        try await withHarness { h in
            try h.addSession(id: "idle", status: .idle)
            try h.addSession(id: "waiting", status: .waitingOnMe)
            try h.addSession(id: "busy")
            h.clock.advance(by: 60)
            #expect(await h.engine.handle(.interrupt(sessionId: "busy")).isEmpty)
            let before = h.runner.calls.count
            await h.engine.checkStalledSessions()
            #expect(h.runner.calls.count == before)
            h.clock.advance(by: 10)
            await h.engine.checkStalledSessions()
            #expect(h.runner.calls.count == before + 1)
            #expect(h.runner.calls.last?.first == "capture-pane")
        }
    }

    @Test func userInputClearsTheFlag() async throws {
        try await withHarness { h in
            try h.addSession()
            h.clock.advance(by: 60)
            await h.engine.checkStalledSessions()
            #expect(await h.engine.needsTerminal == ["s-1"])
            #expect(await h.engine.handle(.sendText(sessionId: "s-1", text: "hello")).isEmpty)
            #expect(await h.engine.needsTerminal.isEmpty)
        }
    }

    @Test func captureFailuresAreToleratedAndLogged() async throws {
        let log = Lines()
        let h = try EngineHarness(respond: { _ in FakeProcessRunner.failure(1, "no pane") }, log: log.append)
        defer { h.cleanup() }
        try h.addSession()
        h.clock.advance(by: 60)
        await h.engine.checkStalledSessions()
        #expect(await h.engine.needsTerminal.isEmpty)
        #expect(log.all.contains("host: could not look at the screen of session s-1"))
    }

    @Test func aStoreFailureSkipsTheCheck() async throws {
        let log = Lines()
        let h = try EngineHarness(log: log.append)
        defer { h.cleanup() }
        try h.store.rawDatabase.execute("DROP TABLE sessions")
        await h.engine.checkStalledSessions()
        #expect(log.all.contains { $0.hasPrefix("host: checking for stalled sessions failed") })
        // An unknown or unreadable session is never flagged, and activity for it is ignored.
        await h.engine.apply(.unrecognised, to: "s-1", stalled: true)
        await h.engine.noteActivity(of: "s-1")
        #expect(await h.engine.needsTerminal.isEmpty)
        #expect(await h.engine.lastSeen.isEmpty)
        #expect(h.runner.calls.isEmpty)
    }

    @Test func aFlagForAGoneSessionIsDropped() async throws {
        try await withHarness { h in
            await h.engine.apply(.unrecognised, to: "ghost", stalled: true)
            #expect(await h.engine.needsTerminal.isEmpty)
        }
    }

    @Test func aFailedAnnouncementIsLogged() async throws {
        let log = Lines()
        let h = try EngineHarness(log: log.append)
        defer { h.cleanup() }
        try h.addSession()
        try h.breakTable("events")
        await h.engine.apply(.unrecognised, to: "s-1", stalled: true)
        #expect(log.all.contains { $0.hasPrefix("host: announcing that session s-1 needs its terminal failed") })
    }

    @Test func retiringForgetsTheSession() async throws {
        try await withHarness { h in
            try h.addSession()
            h.clock.advance(by: 60)
            await h.engine.checkStalledSessions()
            #expect(await h.engine.needsTerminal == ["s-1"])
            #expect(await h.engine.handle(.retire(sessionId: "s-1")).isEmpty)
            #expect(await h.engine.needsTerminal.isEmpty)
            #expect(await h.engine.lastSeen.isEmpty)
        }
    }
}

extension HostEngineDialogTests {
    @Test func anUnannouncedFlagIsNotKept() async throws {
        let h = try EngineHarness()
        defer { h.cleanup() }
        try h.addSession()
        try h.breakTable("events")
        await h.engine.apply(.unrecognised, to: "s-1", stalled: true)
        #expect(await h.engine.needsTerminal.isEmpty)
    }
}
