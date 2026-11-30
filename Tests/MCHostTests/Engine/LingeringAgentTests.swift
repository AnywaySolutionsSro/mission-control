import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// I7, from the I6 review (X5): a Codex thread loaded writable in a folder that Codex no
/// longer trusts. Every attach is refused by the driver, which lets go; the agent runs on
/// under its broker. It is listed, and stopped only on the user's End. Fake brokers only.
@Suite(.timeLimit(.minutes(5)))
struct LingeringAgentTests {
    /// A codex session on a first host, then a second host whose attach the driver refuses
    /// with `failure`.
    private func refusedAttach(_ failure: AgentFailure, agent: AgentKind = .codex) async throws -> (DurableRig, DurableRig.Host, String) {
        let rig = try DurableRig()
        let first = try await rig.host()
        let before = Set(try rig.store.sessions().map(\.id))
        let reply = await first.engine.handle(.startSession(projectPath: rig.project, prompt: nil, permissionMode: .rules, agent: agent))
        #expect(reply.isStarted)
        let id = try #require(try rig.store.sessions().first { !before.contains($0.id) }?.id)
        rig.agents.prepare = { $0.startFailure = failure }
        rig.brokers.entries = [.live(sessionId: id, meta: FakeBrokers.meta(id))]
        return (rig, try await rig.host(), id)
    }

    @Test func aThreadCodexNoLongerTrustsIsListedAndStoppedOnlyOnEnd() async throws {
        let (rig, second, id) = try await refusedAttach(.handshakeFailed(CodexSession.unexpectedSandbox))
        defer { rig.cleanup() }
        let list = await second.engine.lingeringList()
        #expect(list.map(\.id) == ["agent:" + id])
        #expect(list.first?.kind == .agent && list.first?.agent == .codex)
        #expect(list.first?.cwd == rig.project)
        // Listing it stopped nothing.
        #expect(rig.brokers.transports.allSatisfy { $0.stops == 0 })
        #expect(rig.brokers.removed.isEmpty)
        let events = StreamRecorder(await second.engine.subscribe(from: nil))
        defer { events.cancel() }
        #expect(await eventually { events.messages.contains { $0.lingeringIds == ["agent:" + id] } })
        let reply = await second.engine.handle(.endLingeringSessions(ids: ["agent:" + id]))
        #expect(reply == [.lingeringSessions([])])
        // The broker was attached for a moment and stopped with proof; its folder went.
        #expect(rig.brokers.transports.last?.stops == 1)
        #expect(rig.brokers.removed == [id])
        // The session stays; its next start is an agent of its own.
        #expect(rig.status(id) != nil)
        #expect(await !second.engine.isUnreachable(id))
    }

    @Test func aBypassInAFolderCodexNoLongerTrustsIsListedToo() async throws {
        let (rig, second, id) = try await refusedAttach(.refused(CodexSession.untrustedFolder))
        defer { rig.cleanup() }
        #expect(await second.engine.lingeringList().map(\.id) == ["agent:" + id])
    }

    @Test func otherRefusedAttachesAreNotListed() async throws {
        for (failure, agent) in [
            (AgentFailure.handshakeFailed("thread mismatch"), AgentKind.codex),
            (.handshakeFailed(CodexSession.unexpectedSandbox), .claude),
        ] {
            let (rig, second, _) = try await refusedAttach(failure, agent: agent)
            defer { rig.cleanup() }
            #expect(await second.engine.lingeringList().isEmpty)
        }
    }

    @Test func anAgentWhoseStopIsNotProvenStaysListed() async throws {
        let (rig, second, id) = try await refusedAttach(.handshakeFailed(CodexSession.unexpectedSandbox))
        defer { rig.cleanup() }
        rig.brokers.straysHang = true
        let reply = await second.engine.handle(.endLingeringSessions(ids: ["agent:" + id]))
        #expect(reply == [.lingeringSessions(await second.engine.lingeringList()), .error(HostEngine.lingeringNotStopped)])
        #expect(await second.engine.lingeringList().map(\.id) == ["agent:" + id])
        #expect(rig.brokers.removed.isEmpty)
    }

    @Test func anAttachThatGoesThroughLaterTakesItOffTheList() async throws {
        let (rig, second, id) = try await refusedAttach(.handshakeFailed(CodexSession.unexpectedSandbox))
        defer { rig.cleanup() }
        // Codex trusts the folder again: the next attach restores the session.
        rig.agents.prepare = { $0.replay = [.ready(DurableRig.ready)] }
        let session = try #require(try rig.store.sessions().first { $0.id == id })
        _ = try await second.engine.ensureRunning(session)
        #expect(await second.engine.lingeringList().isEmpty)
        // An End that comes after finds nothing to stop.
        let reply = await second.engine.handle(.endLingeringSessions(ids: ["agent:" + id]))
        #expect(reply == [.lingeringSessions([]), .error(HostEngine.lingeringUnknown)])
        #expect(rig.brokers.removed.isEmpty)
    }

    @Test func anEndedSessionIsNoLongerListed() async throws {
        let (rig, second, id) = try await refusedAttach(.handshakeFailed(CodexSession.unexpectedSandbox))
        defer { rig.cleanup() }
        _ = await second.engine.handle(.retire(sessionId: id))
        #expect(await second.engine.lingeringList().isEmpty)
    }

    @Test func anAgentThatRunsIsAttachedPastAnOldTerminalAndThenHeld() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        try rig.store.setConversation(DurableRig.conversation, sessionId: id)
        await first.engine.detachSessions()
        let second = try await rig.host()
        await second.engine.plantLingering(LingeringTerminal(
            name: "demo-old", sessionId: "$7", agent: .claude, conversationId: DurableRig.conversation, folder: nil, pid: 5_100,
            startedAt: Date(timeIntervalSince1970: 1_800_000_000)))
        let session = try #require(try rig.store.sessions().first { $0.id == id })
        // A launch would be a second agent beside the old terminal.
        await #expect(throws: HostEngine.lingeringRefusal("demo-old")) { _ = try await second.engine.ensureRunning(session) }
        #expect(rig.brokers.transports.filter { $0.use == .launch }.count == 1)
        // The agent under its broker runs already: it is attached, and the terminal stays listed.
        rig.agents.prepare = { $0.replay = [.ready(DurableRig.ready)] }
        rig.brokers.entries = [.live(sessionId: id, meta: FakeBrokers.meta(id))]
        _ = try await second.engine.ensureRunning(session, use: .attach)
        #expect(await second.engine.lingeringList().map(\.id) == ["terminal:demo-old"])
        // Two agents may run one conversation now: the session is held, and says why.
        let held = [ServerMessage.error(HostEngine.lingeringText("demo-old"))]
        #expect(await second.engine.handle(.sendText(sessionId: id, text: "hi")) == held)
        #expect(await second.engine.handle(.openInTerminal(sessionId: id, interrupt: false)) == held)
        #expect(await eventually {
            await rig.timelineIds(id, on: second).contains { $0.hasPrefix(HostEngine.noticePrefix) }
        })
        // Neither agent is ended by this.
        #expect(rig.brokers.transports.allSatisfy { $0.stops == 0 })
    }

    @Test func beforeTheFirstListingARestoredSessionTakesNoMessage() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        await first.engine.detachSessions()
        rig.agents.prepare = { $0.replay = [.ready(DurableRig.ready)] }
        rig.brokers.entries = [.live(sessionId: id, meta: FakeBrokers.meta(id))]
        let second = try await rig.host()
        // As in the moment between the re-attach and the listing of old terminals.
        await second.engine.uncheckLingering()
        let checking = [ServerMessage.error(HostEngine.lingeringChecking)]
        #expect(await second.engine.handle(.sendText(sessionId: id, text: "hi")) == checking)
        // A session this run started new is not held by it.
        let fresh = try await rig.startSession(on: second)
        #expect(await second.engine.conflictRefusal(fresh) == nil)
    }

    @Test func anAgentWhoseSessionTheStoreCannotReadStaysListed() async throws {
        let (rig, second, id) = try await refusedAttach(.handshakeFailed(CodexSession.unexpectedSandbox))
        defer { rig.cleanup() }
        try rig.store.rawDatabase.execute("ALTER TABLE sessions RENAME TO gone")
        let list = await second.engine.lingeringList()
        #expect(list.map(\.id) == ["agent:" + id])
        #expect(list.first?.name == "session" && list.first?.agent == .codex)
        #expect(rig.lines.all.contains { $0.contains("for the lingering list failed") })
    }
}

extension HostEngine {
    /// Lists `terminal` as if tmux had shown it.
    func plantLingering(_ terminal: LingeringTerminal) {
        lingering.terminals.append(terminal)
    }

    /// As before the first good listing of old terminals.
    func uncheckLingering() {
        lingering.checked = false
    }
}
