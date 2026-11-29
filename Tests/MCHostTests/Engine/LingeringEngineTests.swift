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
    static let second = "CCCCCCCC-0000-4000-8000-0000000000C7"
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
            $0.ids[name] = "$\(pid)"
            $0.listed[name] = ["\(pid)\t\(dead ? 1 : 0)\t\(path)\t\(command)"]
        }
        processes.run(pid, startedAt: started)
    }

    static func ids(_ engine: HostEngine) async -> [String] {
        await engine.lingeringList().map(\.id)
    }
}

@Suite(.timeLimit(.minutes(5)))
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
            conversationId: OldTerminal.conversation.lowercased(), cwd: LingeringTerminals.canonical("/tmp/demo")))
        // Codex's `--cd` names its folder; the pane's own is not absolute.
        #expect(list[1].agent == .codex && list[1].cwd == LingeringTerminals.canonical("/tmp/demo"))
        // The conversation they name is held: no session, live or resumed, may take it.
        #expect(await !t.engine.conversationIsFree(OldTerminal.conversation, for: ""))
        #expect(await t.engine.lingeringHolder(of: OldTerminal.conversation.lowercased()) == "demo-aaaaaa")
        #expect(t.processes.killed.isEmpty)
        #expect(!t.tmux.state.withLock { $0.windows.isEmpty })
    }

    @Test func aHandOffWindowIsNeverListed() async throws {
        let t = try await HandoffHarness()
        let session = try await t.started()
        #expect(await t.open(session.id) == [])
        OldTerminal.add(session.name, pid: 5_010, to: t.tmux, t.processes)
        await t.engine.listLingeringTerminals()
        #expect(await OldTerminal.ids(t.engine).isEmpty)
    }

    @Test func aTuiThatSharesADrivenSessionsNameIsLeftToTheUser() async throws {
        let t = try await HandoffHarness()
        let session = try await t.started()
        OldTerminal.add(session.name, pid: 5_011, command: "claude", path: "/var/empty", to: t.tmux, t.processes)
        await t.engine.listLingeringTerminals()
        #expect(await OldTerminal.ids(t.engine) == ["terminal:" + session.name])
        // The hand-off tick does not close it: only the user's End does.
        try await t.engine.reconcileSessions()
        #expect(t.tmux.windows.contains(session.name))
        #expect(t.tmux.state.withLock { $0.killTargets }.isEmpty)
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
        // The kill named tmux's id of that session, never a name.
        #expect(t.tmux.state.withLock { $0.killTargets } == ["$5001"])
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

    @Test func anOldCodexTuiHoldsEveryConversationOfItsFolder() async throws {
        let t = try await HandoffHarness()
        let session = try await t.started(agent: .codex)
        await t.engine.stopAgent(of: session.id)
        await t.engine.forgetFreshConversations()
        let folder = try #require(try t.h.store.launchRecord(sessionId: session.id)).workingDirectory
        // A new-thread Codex TUI of the old engine names no conversation, only its folder.
        let command = "/opt/codex/bin/codex --cd \(folder) --sandbox workspace-write --ask-for-approval on-request --no-alt-screen"
        OldTerminal.add("demo-codex1", pid: 5_030, command: command, path: "/", to: t.tmux, t.processes)
        await t.engine.listLingeringTerminals()
        await #expect(throws: HostEngine.lingeringRefusal("demo-codex1")) { _ = try await t.engine.ensureRunning(session) }
        // The session was marked: it is held with a notice that points to the banner.
        #expect(await t.engine.handle(.sendText(sessionId: session.id, text: "hi")) == [.error(HostEngine.lingeringText("demo-codex1"))])
        #expect(await eventually {
            await t.h.timelineItems(session.id).contains { $0.kind == .notice(text: HostEngine.lingeringNotice("demo-codex1")) }
        })
        // Once the TUI is gone, the session is free again.
        t.tmux.set { $0.windows.remove("demo-codex1") }
        try await t.engine.reconcileSessions()
        #expect(await t.engine.conflictRefusal(session.id) == nil)
    }

    @Test func anOldClaudeTuiHoldsAnotherConversationOfItsFolder() async throws {
        let t = try await HandoffHarness { $0[1].conversation = OldTerminal.second }
        let session = try await t.started()
        await t.engine.stopAgent(of: session.id)
        await t.engine.forgetFreshConversations()
        let folder = try #require(try t.h.store.launchRecord(sessionId: session.id)).workingDirectory
        // Its argv names another conversation: after `/resume` in the TUI it may run any.
        let other = "/opt/claude/bin/claude --resume BBBBBBBB-0000-4000-8000-0000000000B7"
        OldTerminal.add("demo-claude", pid: 5_031, command: other, path: folder, to: t.tmux, t.processes)
        await t.engine.listLingeringTerminals()
        await #expect(throws: HostEngine.lingeringRefusal("demo-claude")) { _ = try await t.engine.ensureRunning(session) }
        // A conversation this run started new is held only by a TUI that names it.
        let fresh = try await t.h.start(prompt: "Reply with the word hi")
        #expect(await eventually { (try? t.h.store.launch(sessionId: fresh)?.conversationId) == OldTerminal.second.lowercased() })
        await t.engine.listLingeringTerminals()
        #expect(await t.engine.conflictRefusal(fresh) == nil)
        #expect(await t.engine.conflictRefusal(session.id) != nil)
    }

    @Test func aTuiWhoseFolderIsUnknownHoldsEveryConversationOfItsAgent() async throws {
        let t = try await HandoffHarness()
        let session = try await t.started()
        await t.engine.stopAgent(of: session.id)
        await t.engine.forgetFreshConversations()
        OldTerminal.add("demo-nofold", pid: 5_032, command: "'/Applications/My Tools/claude' --resume x", path: "", to: t.tmux, t.processes)
        await t.engine.listLingeringTerminals()
        await #expect(throws: HostEngine.lingeringRefusal("demo-nofold")) { _ = try await t.engine.ensureRunning(session) }
    }

    // tmux is there and its server answers with a failure (exit 1, another message).
    @Test func nothingIsResumedBeforeTheFirstGoodListing() async throws {
        let t = try await HandoffHarness(before: { tmux, _ in tmux.set { $0.failing = ["list-panes"] } })
        let session = try await t.started()
        await t.engine.stopAgent(of: session.id)
        await #expect(throws: AgentFailure.refused(HostEngine.lingeringCheckingCode)) { _ = try await t.engine.ensureRunning(session) }
        #expect(AgentFailure.refused(HostEngine.lingeringCheckingCode).message == HostEngine.lingeringChecking)
        #expect(HostErrorCode(hostText: HostEngine.lingeringChecking) == .busy)
        t.tmux.set { $0.failing = [] }
        try await t.engine.reconcileSessions()
        _ = try await t.engine.ensureRunning(session)
    }

    @Test func aServerWhoseSocketIsGoneOrStaleIsAnEmptyListing() async throws {
        // No file at either socket path, or a file nothing listens on: no server runs.
        let t = try await HandoffHarness(tmuxSocket: TmuxSocketProbe { _ in .absent }, before: { tmux, _ in
            tmux.set { $0.failing = ["list-panes"] }
        })
        let session = try await t.started()
        await t.engine.stopAgent(of: session.id)
        await t.engine.forgetFreshConversations()
        _ = try await t.engine.ensureRunning(session)
        #expect(await OldTerminal.ids(t.engine).isEmpty)
    }

    @Test(arguments: [TmuxSocketState.live, .unknown])
    func aServerThatMayRunKeepsCheckingWhateverItsProgram(state: TmuxSocketState) async throws {
        // tmux's program may be gone, but a server answers (or may) on its socket.
        let t = try await HandoffHarness(tmuxSocket: TmuxSocketProbe { _ in state }, before: { tmux, _ in
            tmux.set { $0.failing = ["list-panes"] }
        })
        let session = try await t.started()
        await t.engine.stopAgent(of: session.id)
        await t.engine.forgetFreshConversations()
        await #expect(throws: AgentFailure.refused(HostEngine.lingeringCheckingCode)) { _ = try await t.engine.ensureRunning(session) }
    }

    @Test func aCheckThatKeepsFailingIsShownAndRetryEndsIt() async throws {
        let t = try await HandoffHarness(before: { tmux, _ in tmux.set { $0.failing = ["list-panes"] } })
        let session = try await t.started()
        await t.engine.forgetFreshConversations()
        let events = StreamRecorder(await t.engine.subscribe(from: nil))
        defer { events.cancel() }
        // The start failed once; two failed ticks make three.
        try await t.engine.reconcileSessions()
        #expect(!events.messages.contains(.lingeringCheckFailed(true)))
        try await t.engine.reconcileSessions()
        #expect(await eventually { events.messages.contains(.lingeringCheckFailed(true)) })
        // The session that waits for the check says why.
        #expect(await eventually {
            await t.h.timelineItems(session.id).contains { $0.kind == .notice(text: HostEngine.lingeringStuckNotice()) }
        })
        // A new client is told at once.
        let late = StreamRecorder(await t.engine.subscribe(from: nil))
        defer { late.cancel() }
        #expect(await eventually { late.messages.contains(.lingeringCheckFailed(true)) })
        // A Retry within a second of the last listing lists nothing.
        let listings = t.tmux.state.withLock { $0.paneListings }
        #expect(await t.engine.handle(.retryLingeringCheck) == [.lingeringCheckFailed(true)])
        #expect(t.tmux.state.withLock { $0.paneListings } == listings)
        // Retry while tmux still fails: still stuck. Once it answers: free.
        t.h.clock.advance(by: 2)
        #expect(await t.engine.handle(.retryLingeringCheck) == [.lingeringCheckFailed(true), .lingeringSessions([])])
        t.tmux.set { $0.failing = [] }
        t.h.clock.advance(by: 2)
        #expect(await t.engine.handle(.retryLingeringCheck) == [.lingeringCheckFailed(false), .lingeringSessions([])])
        // Not stuck any more: a Retry lists nothing.
        t.h.clock.advance(by: 2)
        let after = t.tmux.state.withLock { $0.paneListings }
        #expect(await t.engine.handle(.retryLingeringCheck) == [.lingeringCheckFailed(false)])
        #expect(t.tmux.state.withLock { $0.paneListings } == after)
        #expect(await eventually { events.messages.last == .lingeringCheckFailed(false) })
        await t.engine.stopAgent(of: session.id)
        _ = try await t.engine.ensureRunning(session)
    }

    @Test func continuingWithoutCheckingNeedsPresenceFromALaptopAndIsLogged() async throws {
        let log = DriveLog()
        let t = try await HandoffHarness(log: LogSink(write: log.sink), before: { tmux, _ in tmux.set { $0.failing = ["list-panes"] } })
        let session = try await t.started()
        await t.engine.stopAgent(of: session.id)
        await t.engine.forgetFreshConversations()
        let laptop = ClientOutbox()
        laptop.setPresence(.remote(key: nil))
        let refused = await t.engine.handle(.skipLingeringCheck(), client: laptop)
        #expect(refused.count == 1 && refused != [.lingeringCheckFailed(false)])
        await #expect(throws: AgentFailure.refused(HostEngine.lingeringCheckingCode)) { _ = try await t.engine.ensureRunning(session) }
        #expect(await t.engine.handle(.skipLingeringCheck()) == [.lingeringCheckFailed(false)])
        #expect(log.contains("continue without checking"))
        _ = try await t.engine.ensureRunning(session)
        // A second one changes nothing and logs nothing more.
        #expect(await t.engine.handle(.skipLingeringCheck()) == [.lingeringCheckFailed(false)])
        #expect(log.all.filter { $0.contains("continue without checking") }.count == 1)
        #expect(try await t.engine.presenceStatement(for: .skipLingeringCheck())?.0 == .skipLingeringCheck)
        #expect(ClientMessage.retryLingeringCheck.isSlowRequest && ClientMessage.skipLingeringCheck().isSlowRequest)
    }

    @Test func retiringAHeldSessionClearsItsMark() async throws {
        let t = try await HandoffHarness()
        let session = try await t.started()
        OldTerminal.add("demo-old333", pid: 5_041, command: "claude --resume \(HandoffHarness.conversation)", to: t.tmux, t.processes)
        await t.engine.listLingeringTerminals()
        #expect(await t.engine.conflictRefusal(session.id) != nil)
        _ = await t.engine.handle(.retire(sessionId: session.id))
        #expect(await t.engine.conflictRefusal(session.id) == nil)
        #expect(await OldTerminal.ids(t.engine) == ["terminal:demo-old333"])
    }

    @Test func aHeldSessionIsNotForkedNorHandedToATerminal() async throws {
        let t = try await HandoffHarness()
        let session = try await t.started()
        let command = "/opt/claude/bin/claude --resume \(HandoffHarness.conversation)"
        OldTerminal.add("demo-old222", pid: 5_040, command: command, to: t.tmux, t.processes)
        await t.engine.listLingeringTerminals()
        let held = [ServerMessage.error(HostEngine.lingeringText("demo-old222"))]
        #expect(await t.open(session.id) == held)
        let fork = await t.engine.handle(.runCommand(sessionId: session.id, command: .fork(itemId: nil)))
        #expect(fork == held)
        // Neither agent was ended.
        #expect(await t.engine.liveSessionIds == [session.id])
        #expect(t.tmux.state.withLock { $0.killTargets }.isEmpty)
    }

    @Test func aLaptopProvesItsEndForExactlyTheseIds() async throws {
        let t = try await HandoffHarness(before: { tmux, processes in OldTerminal.add("demo-aaaaaa", pid: 5_001, to: tmux, processes) })
        let laptop = ClientOutbox()
        laptop.setPresence(.remote(key: nil))
        let reply = await t.engine.handle(.endLingeringSessions(ids: ["terminal:demo-aaaaaa"]), client: laptop)
        #expect(reply.count == 1)
        #expect(reply.first?.lingeringIds == nil)
        #expect(t.tmux.windows == ["demo-aaaaaa"])
        #expect(try await t.engine.presenceStatement(for: .endLingeringSessions(ids: ["a", "b"]))?.0 == .endLingering(ids: ["a", "b"]))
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

extension HostEngine {
    /// What a restart forgets: no conversation counts as started new in this run.
    func forgetFreshConversations() {
        lingering.fresh = []
    }
}

extension ServerMessage {
    /// The ids of a `lingeringSessions` message; nil for any other.
    var lingeringIds: [String]? {
        guard case .lingeringSessions(let list) = self else { return nil }
        return list.map(\.id)
    }
}

/// The Resume list checks the same hold as a launch.
@Suite(.timeLimit(.minutes(5)))
struct LingeringResumeListTests {
    @Test func theResumeListRefusesAConversationAnOldTuiMayRun() async throws {
        try await withLifecycle { h in
            let dir = h.home + "/.claude/projects/" + ConversationIndex.claudeDirectoryName(h.projectPath)
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try Data(#"{"type":"user","message":{"content":"hello there"}}"#.utf8).write(
                to: URL(fileURLWithPath: dir + "/" + Fake.claudeId + ".jsonl"))
            // An old Claude TUI in the project's folder that names another conversation.
            await h.engine.plantLingering(LingeringTerminal(
                name: "demo-old", sessionId: "$3", agent: .claude, conversationId: nil,
                folder: LingeringTerminals.canonical(h.projectPath), pid: 5_200, startedAt: OldTerminal.started))
            let reply = await h.engine.handle(
                .resumeConversation(projectPath: h.projectPath, agent: .claude, conversationId: Fake.claudeId))
            #expect(reply == [.error(HostEngine.lingeringText("demo-old"))])
            #expect(try h.store.sessions().isEmpty)
            #expect(h.recorder.specs.isEmpty)
        }
    }
}

@Suite(.timeLimit(.minutes(5)))
struct LingeringCloseTests {
    @Test func aTerminalWhoseEndCannotBeSeenIsReported() async throws {
        let t = try await HandoffHarness(before: { tmux, processes in OldTerminal.add("demo-aaaaaa", pid: 5_001, to: tmux, processes) })
        // tmux kills it but can no longer list its sessions: the end is not proven.
        t.tmux.set { $0.failing = ["list-sessions"] }
        let reply = await t.engine.handle(.endLingeringSessions(ids: ["terminal:demo-aaaaaa"]))
        #expect(reply.last == .error(HostEngine.lingeringNotEnded))
    }
}
