import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// I7: TUIs a build from before structured sessions left in the app's tmux server. Every
/// tmux here is a `HandoffTmux` (server `mc-fake`) and every process a `FakeProcesses` row:
/// no tmux, agent or terminal runs.
enum OldTerminal {
    static let conversation = "AAAAAAAA-0000-4000-8000-0000000000A7"
    static let started = Date(timeIntervalSince1970: 1_800_000_100)
    static let claude =
        "/usr/bin/env -u CLAUDECODE PATH=/usr/bin:/bin /opt/claude/bin/claude --settings /tmp/mc/s.json --permission-mode default --resume \(conversation)"
    static let codex = "/opt/codex/bin/codex resume \(conversation) --cd /tmp/demo --sandbox workspace-write"

    /// A window `name` whose pane runs `command` as `pid`, started at `started`.
    static func add(
        _ name: String, pid: Int32, command: String = claude, dead: Bool = false, path: String = "/tmp/demo",
        to tmux: HandoffTmux, _ processes: FakeProcesses
    ) {
        tmux.set {
            $0.windows.insert(name)
            $0.listed[name] = ["\(pid)\t\(dead ? 1 : 0)\t\(path)\t\(command)"]
        }
        processes.run(pid, startedAt: started)
    }

    static func ids(_ engine: HostEngine) async -> [String] {
        await engine.lingeringList().map(\.id)
    }
}

@Suite(.timeLimit(.minutes(1)))
struct LingeringEngineTests {
    @Test func theTuisOfAnEarlierBuildAreListedAtStartAndNothingElse() async throws {
        let t = try await HandoffHarness(before: { tmux, processes in
            OldTerminal.add("demo-aaaaaa", pid: 5_001, to: tmux, processes)
            OldTerminal.add("demo-cccccc", pid: 5_002, command: OldTerminal.codex, path: "relative", to: tmux, processes)
            // A sign-in window, a shell, a dead pane and a pane whose process is gone: none is one.
            OldTerminal.add("login-claude", pid: 5_003, command: "/opt/claude/bin/claude auth login", to: tmux, processes)
            OldTerminal.add("notes", pid: 5_004, command: "/bin/zsh -l", to: tmux, processes)
            OldTerminal.add("demo-dddddd", pid: 5_005, dead: true, to: tmux, processes)
            OldTerminal.add("demo-eeeeee", pid: 5_006, to: tmux, processes)
            processes.end(5_006)
        })
        let list = await t.engine.lingeringList()
        #expect(list.map(\.id) == ["terminal:demo-aaaaaa", "terminal:demo-cccccc"])
        #expect(list[0] == LingeringSession(
            id: "terminal:demo-aaaaaa", kind: .terminal, agent: .claude, name: "demo-aaaaaa",
            conversationId: OldTerminal.conversation.lowercased(), cwd: "/tmp/demo"))
        #expect(list[1].agent == .codex && list[1].cwd == nil)
        // The conversation they name is held: no session, live or resumed, may take it.
        #expect(await !t.engine.conversationIsFree(OldTerminal.conversation, for: ""))
        #expect(await t.engine.lingeringHolder(of: OldTerminal.conversation.lowercased()) == "demo-aaaaaa")
        #expect(t.processes.killed.isEmpty)
        #expect(!t.tmux.state.withLock { $0.windows.isEmpty })
    }

    @Test func aStoredSessionsWindowIsNeverListed() async throws {
        let t = try await HandoffHarness()
        let session = try await t.started()
        OldTerminal.add(session.name, pid: 5_010, to: t.tmux, t.processes)
        await t.engine.listLingeringTerminals()
        #expect(await OldTerminal.ids(t.engine).isEmpty)
    }

    @Test func aSessionOnAConversationAnOldTerminalHoldsStartsNothing() async throws {
        let t = try await HandoffHarness()
        let session = try await t.started()
        await t.engine.stopAgent(of: session.id)
        // An old TUI turns out to run the session's conversation.
        let command = "/opt/claude/bin/claude --resume \(HandoffHarness.conversation)"
        OldTerminal.add("demo-old111", pid: 5_020, command: command, to: t.tmux, t.processes)
        await t.engine.listLingeringTerminals()
        await #expect(throws: HostEngine.lingeringRefusal("demo-old111")) { _ = try await t.engine.ensureRunning(session) }
        let reply = await t.engine.handle(.sendText(sessionId: session.id, text: "hi"))
        #expect(reply == [.error(HostEngine.lingeringText("demo-old111"))])
        #expect(HostEngine.lingeringRefusal("demo-old111").message == HostEngine.lingeringText("demo-old111"))
        #expect(HostErrorCode(hostText: HostEngine.lingeringText("demo-old111")) == .busy)
        #expect(t.agents[1].stops == 0)
    }

    @Test func endKillsOnlyTheVerifiedTerminalAndFreesItsConversation() async throws {
        let t = try await HandoffHarness(before: { tmux, processes in
            OldTerminal.add("demo-aaaaaa", pid: 5_001, to: tmux, processes)
            OldTerminal.add("demo-bbbbbb", pid: 5_002, command: OldTerminal.codex.replacingOccurrences(of: "A7", with: "B7"), to: tmux, processes)
        })
        // Its TUI goes with its window, as with a hang-up.
        let processes = t.processes
        t.tmux.set { $0.onKill = { processes.end(5_001) } }
        let events = StreamRecorder(await t.engine.subscribe(from: nil))
        defer { events.cancel() }
        // A new client is told the list after its snapshot.
        #expect(await eventually { events.messages.contains { $0.lingeringIds?.count == 2 } })
        let reply = await t.engine.handle(.endLingeringSessions(ids: ["terminal:demo-aaaaaa"]))
        #expect(reply.count == 1)
        #expect(reply.first?.lingeringIds == ["terminal:demo-bbbbbb"])
        #expect(t.tmux.windows == ["demo-bbbbbb"])
        #expect(t.tmux.state.withLock { $0.failing.isEmpty })
        #expect(await t.engine.conversationIsFree(OldTerminal.conversation, for: ""))
        // Every client hears the change.
        #expect(await eventually { events.messages.last?.lingeringIds == ["terminal:demo-bbbbbb"] })
        #expect(t.processes.killed.isEmpty)
    }

    @Test func aTuiThatOutlivesItsWindowIsKilledByItsIdentityOnly() async throws {
        let t = try await HandoffHarness(before: { tmux, processes in
            OldTerminal.add("demo-aaaaaa", pid: 5_001, to: tmux, processes)
            // Another process of the same pane's group, which the window ran too.
            processes.run(5_050, startedAt: OldTerminal.started, group: 5_001)
        })
        let reply = await t.engine.handle(.endLingeringSessions(ids: ["terminal:demo-aaaaaa"]))
        #expect(reply == [.lingeringSessions([])])
        // Only the group the listed process leads was signalled.
        #expect(t.processes.killed == [5_001])
    }

    @Test func aTerminalWhoseProcessIsNotTheListedOneIsNotEnded() async throws {
        let t = try await HandoffHarness(before: { tmux, processes in
            OldTerminal.add("demo-aaaaaa", pid: 5_001, to: tmux, processes)
            OldTerminal.add("demo-bbbbbb", pid: 5_002, to: tmux, processes)
            OldTerminal.add("demo-cccccc", pid: 5_003, to: tmux, processes)
        })
        // Another process got the pid; another pid runs the window; a shell replaced the agent.
        t.processes.run(5_001, startedAt: OldTerminal.started.addingTimeInterval(5))
        t.processes.run(5_009, startedAt: OldTerminal.started)
        t.tmux.set { $0.listed["demo-bbbbbb"] = ["5009\t0\t/tmp/demo\t\(OldTerminal.claude)"] }
        t.tmux.set { $0.listed["demo-cccccc"] = ["5003\t0\t/tmp/demo\t/bin/zsh"] }
        let ids = ["demo-aaaaaa", "demo-bbbbbb", "demo-cccccc"].map { "terminal:" + $0 }
        let reply = await t.engine.handle(.endLingeringSessions(ids: ids))
        #expect(reply.last == .error(HostEngine.lingeringChanged))
        #expect(t.tmux.windows.count == 3)
        #expect(!t.order.all.contains("tmux.kill-session"))
        // The listing read afterwards is what holds now: only the window whose pid changed
        // hands over to its new process, which is listed as itself.
        #expect(await OldTerminal.ids(t.engine) == ["terminal:demo-aaaaaa", "terminal:demo-bbbbbb"])
    }

    @Test func endAllEndsEachListedTerminalOnceAndReportsTheRest() async throws {
        let t = try await HandoffHarness(before: { tmux, processes in
            OldTerminal.add("demo-aaaaaa", pid: 5_001, to: tmux, processes)
            OldTerminal.add("demo-bbbbbb", pid: 5_002, to: tmux, processes)
        })
        let ids = ["terminal:demo-aaaaaa", "terminal:demo-bbbbbb", "terminal:demo-aaaaaa", "terminal:nope", "agent:nope", "other"]
        let reply = await t.engine.handle(.endLingeringSessions(ids: ids))
        #expect(reply == [.lingeringSessions([]), .error(HostEngine.lingeringUnknown)])
        #expect(t.tmux.windows.isEmpty)
        #expect(t.order.all.filter { $0 == "tmux.kill-session" }.count == 2)
    }

    @Test(arguments: [[String](), Array(repeating: "terminal:x", count: LingeringSession.maxCount + 1)])
    func anEmptyOrOverlongRequestEndsNothing(ids: [String]) async throws {
        let t = try await HandoffHarness(before: { tmux, processes in OldTerminal.add("demo-aaaaaa", pid: 5_001, to: tmux, processes) })
        #expect(await t.engine.handle(.endLingeringSessions(ids: ids)) == [.error(HostEngine.lingeringInvalid)])
        #expect(t.tmux.windows == ["demo-aaaaaa"])
    }

    @Test func anOverlongIdIsUnknown() async throws {
        let t = try await HandoffHarness()
        let id = "terminal:" + String(repeating: "a", count: LingeringSession.maxIdBytes)
        #expect(await t.engine.handle(.endLingeringSessions(ids: [id])) == [.lingeringSessions([]), .error(HostEngine.lingeringUnknown)])
    }

    @Test func aTerminalThatStaysIsReported() async throws {
        let t = try await HandoffHarness(before: { tmux, processes in OldTerminal.add("demo-aaaaaa", pid: 5_001, to: tmux, processes) })
        t.tmux.set { $0.killLeavesWindow = true }
        let reply = await t.engine.handle(.endLingeringSessions(ids: ["terminal:demo-aaaaaa"]))
        #expect(reply.last == .error(HostEngine.lingeringNotEnded))
        #expect(await OldTerminal.ids(t.engine) == ["terminal:demo-aaaaaa"])
        #expect(await !t.engine.conversationIsFree(OldTerminal.conversation, for: ""))
    }

    @Test func aTmuxThatCannotListEndsNothing() async throws {
        let t = try await HandoffHarness(before: { tmux, processes in OldTerminal.add("demo-aaaaaa", pid: 5_001, to: tmux, processes) })
        t.tmux.set { $0.failing = ["list-panes"] }
        let reply = await t.engine.handle(.endLingeringSessions(ids: ["terminal:demo-aaaaaa"]))
        #expect(reply == [.lingeringSessions(await t.engine.lingeringList()), .error(HostEngine.lingeringTmuxFailed)])
        #expect(t.tmux.windows == ["demo-aaaaaa"])
        // The listing kept what it had: the conversation is still held.
        #expect(await !t.engine.conversationIsFree(OldTerminal.conversation, for: ""))
    }

    @Test func aTerminalThatEndedByItselfLeavesTheListOnTheTick() async throws {
        let t = try await HandoffHarness(before: { tmux, processes in OldTerminal.add("demo-aaaaaa", pid: 5_001, to: tmux, processes) })
        let events = StreamRecorder(await t.engine.subscribe(from: nil))
        defer { events.cancel() }
        t.tmux.set { $0.windows.remove("demo-aaaaaa") }
        try await t.engine.reconcileSessions()
        #expect(await OldTerminal.ids(t.engine).isEmpty)
        #expect(await eventually { events.messages.last?.lingeringIds == [] })
        // With nothing listed, the tick asks tmux for no panes.
        let before = t.tmux.state.withLock { $0.paneListings }
        try await t.engine.reconcileSessions()
        #expect(t.tmux.state.withLock { $0.paneListings } == before)
    }

    @Test func aListingThatFailedAtStartIsTriedAgainOnTheTick() async throws {
        let t = try await HandoffHarness(before: { tmux, processes in
            OldTerminal.add("demo-aaaaaa", pid: 5_001, to: tmux, processes)
            tmux.set { $0.failing = ["list-panes"] }
        })
        #expect(await OldTerminal.ids(t.engine).isEmpty)
        t.tmux.set { $0.failing = [] }
        try await t.engine.reconcileSessions()
        #expect(await OldTerminal.ids(t.engine) == ["terminal:demo-aaaaaa"])
    }

    @Test func aNewClientWithNothingListedIsToldNothing() async throws {
        let t = try await HandoffHarness()
        let events = StreamRecorder(await t.engine.subscribe(from: nil))
        defer { events.cancel() }
        #expect(await eventually { !events.messages.isEmpty })
        #expect(!events.messages.contains { $0.lingeringIds != nil })
    }

    @Test func endIsASlowRequestThatNamesNoSession() {
        let message = ClientMessage.endLingeringSessions(ids: ["terminal:a"])
        #expect(message.isSlowRequest)
        #expect(message.errorSubject.request == "endLingeringSessions")
        #expect(HostErrorCode(hostText: HostEngine.lingeringUnknown) == .unknownItem)
        for text in [HostEngine.lingeringChanged, HostEngine.lingeringNotEnded, HostEngine.lingeringNotStopped] {
            #expect(HostErrorCode(hostText: text) == .failed)
        }
    }
}

extension ServerMessage {
    /// The ids of a `lingeringSessions` message; nil for any other.
    var lingeringIds: [String]? {
        guard case .lingeringSessions(let list) = self else { return nil }
        return list.map(\.id)
    }
}
