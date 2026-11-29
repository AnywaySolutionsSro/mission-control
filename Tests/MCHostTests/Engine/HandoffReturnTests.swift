import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// Returning from a terminal, the reconcile tick, and what keeps an agent from starting
/// beside a terminal.
@Suite(.timeLimit(.minutes(5))) struct HandoffReturnTests {
    // MARK: Return

    @Test func returningKillsTheWindowBeforeAnyResume() async throws {
        let t = try await HandoffHarness { $0[1].past = [TimelineItem(id: "h-1", at: Date(timeIntervalSince1970: 1), kind: .notice(text: "from the terminal"))] }
        defer { t.h.cleanup() }
        let session = try await t.started()
        #expect(await t.open(session.id) == [])
        let events = await t.h.subscribe()
        #expect(await t.comeBack(session.id) == [])
        #expect(t.order.all.suffix(2) == ["tmux.kill-session", "tmux.list"])
        #expect(t.drive(session.id) == .structured)
        #expect(await t.h.status(session.id) == .idle)
        #expect(t.tmux.windows.isEmpty)
        #expect(await events.waitFor { $0.contains { $0.updatedSession?.drive == .structured } })
        // Nothing was started: the agent resumes on the next input.
        #expect(t.h.recorder.specs.count == 1)
        #expect(await t.engine.liveSessionIds.isEmpty)
        // Nothing of the conversation counts as read any more: the next watch reads the
        // agent's files again, and the next launch its history.
        #expect(await t.engine.timelineWillBeSeededAgain(session.id))
        // A second return is a repeat.
        #expect(await t.comeBack(session.id) == [])
        // The next launch resumes the conversation and seeds what the terminal added.
        _ = try await t.engine.ensureRunning(try #require(try t.h.session(session.id)))
        #expect(t.h.recorder.specs.last?.conversation == .resume(id: HandoffHarness.conversation))
        #expect(t.agents[1].histories == 1)
        #expect(await t.h.timelineIds(session.id) == ["h-1"])
        events.cancel()
    }

    @Test func aRemoteClientNeedsPresenceToCloseALiveTerminal() async throws {
        let t = try await HandoffHarness()
        defer { t.h.cleanup() }
        let session = try await t.started()
        #expect(await t.open(session.id) == [])
        let key = LaptopKey()
        let laptop = ClientOutbox()
        laptop.setPresence(.remote(key: key.raw))
        let now = t.h.clock.now
        func comeBack(_ proof: PresenceProof?, from client: ClientOutbox = laptop) async -> [ServerMessage] {
            await t.engine.handle(.returnFromTerminal(sessionId: session.id, proof: proof), client: client)
        }
        // The agent in the terminal still runs: closing it from a laptop needs the user. A
        // request without a proof is told so by code, so the client can ask and send again.
        let required: [ServerMessage] = [.failure(HostError(.presenceRequired, message: PresenceGate.Refusal.missing.message))]
        #expect(await comeBack(nil) == required)
        let opening = try key.proof(.openInTerminal(sessionId: session.id, interrupt: false), at: now)
        #expect(await comeBack(opening) == [.error(PresenceGate.Refusal.invalid.message)])
        let other = try key.proof(.returnFromTerminal(sessionId: "s-other"), at: now)
        #expect(await comeBack(other) == [.error(PresenceGate.Refusal.invalid.message)])
        let unenrolled = ClientOutbox()
        unenrolled.setPresence(.remote(key: nil))
        #expect(await comeBack(nil, from: unenrolled) == [.error(PresenceGate.Refusal.notEnrolled.message)])
        // A tmux that cannot say counts as a live terminal.
        t.tmux.set { $0.failing = ["list-sessions"] }
        #expect(await comeBack(nil) == required)
        t.tmux.set { $0.failing = [] }
        #expect(t.drive(session.id) == .terminal)
        #expect(t.tmux.windows == [session.name])
        #expect(!t.steps.contains("tmux.kill-session"))
        // With the proof it closes.
        let proof = try key.proof(.returnFromTerminal(sessionId: session.id), at: now)
        #expect(await comeBack(proof) == [])
        #expect(t.drive(session.id) == .structured)
    }

    @Test func aTerminalWhoseAgentExitedReturnsWithoutPresence() async throws {
        let t = try await HandoffHarness()
        defer { t.h.cleanup() }
        let session = try await t.started()
        #expect(await t.open(session.id) == [])
        let laptop = ClientOutbox()
        laptop.setPresence(.remote(key: LaptopKey().raw))
        // The user quit the agent in the terminal: its window is gone, nothing is ended.
        t.tmux.set { $0.windows = [] }
        #expect(await t.engine.handle(.returnFromTerminal(sessionId: session.id), client: laptop) == [])
        #expect(t.drive(session.id) == .structured)
        // The agent's process, by the pid and start time read when the window opened, decides.
        t.tmux.set { $0.panes[session.name] = [4_242] }
        t.processes.run(4_242, startedAt: TerminalHandoffTests.started)
        #expect(await t.open(session.id) == [])
        func comeBack() async -> [ServerMessage] {
            await t.engine.handle(.returnFromTerminal(sessionId: session.id), client: laptop)
        }
        // The window went and the agent in it did not: it still needs the user.
        t.tmux.set { $0.windows = [] }
        t.processes.set { $0.survivesKill = true }
        #expect(await comeBack() == [.failure(HostError(.presenceRequired, message: PresenceGate.Refusal.missing.message))])
        #expect(t.drive(session.id) == .terminal)
        // The agent exited while its window is still listed: no prompt, and the return closes it.
        t.tmux.set { $0.windows = [session.name] }
        t.processes.end(4_242)
        #expect(await comeBack() == [])
        #expect(t.drive(session.id) == .structured)
        // Nor is one asked for a session that is not in a terminal, or that nobody has.
        #expect(await t.engine.handle(.returnFromTerminal(sessionId: session.id), client: laptop) == [])
        #expect(await t.engine.handle(.returnFromTerminal(sessionId: "nobody"), client: laptop) == returnError(.unknownSession))
    }

    @Test func aTerminalFromBeforeARestartIsClosedByWhatItsWindowRuns() async throws {
        let t = try await HandoffHarness()
        defer { t.h.cleanup() }
        // The host restarted: it kept nothing in memory about the window of this session.
        let session = try t.h.addSession(id: "before", status: .idle).with(drive: .terminal)
        try t.h.store.upsert(session)
        t.tmux.set { $0.windows = [session.name]; $0.panes[session.name] = [4_242] }
        t.processes.run(4_242, startedAt: TerminalHandoffTests.started)
        // A client watched the session while it was in the terminal: the conversation's files
        // were looked for once, and would not be looked for again.
        try t.h.store.saveLaunch(LaunchRecord(
            sessionId: session.id, agent: .claude, conversationId: HandoffHarness.conversation, workingDirectory: session.projectPath))
        await t.engine.seedColdHistory(of: session)
        #expect(await !t.engine.timelineWillBeSeededAgain(session.id))
        #expect(await t.comeBack(session.id) == [])
        // The agent in the window ignored its end and was killed by the identity read from it.
        #expect(t.processes.killed == [4_242])
        #expect(t.drive(session.id) == .structured)
        // The return forgets that look: what the terminal wrote is read at the next watch.
        #expect(await t.engine.timelineWillBeSeededAgain(session.id))
    }

    @Test func aTerminalThatWillNotCloseKeepsTheConversation() async throws {
        let t = try await HandoffHarness()
        defer { t.h.cleanup() }
        let session = try await t.started()
        #expect(await t.open(session.id) == [])
        t.tmux.set { $0.killLeavesWindow = true }
        #expect(await t.comeBack(session.id) == returnError(.terminal))
        #expect(t.drive(session.id) == .terminal)
        await #expect(throws: AgentFailure.refused(HostEngine.inTerminalCode)) { try await t.engine.ensureRunning(session) }
        #expect(t.h.recorder.specs.count == 1)
    }

    @Test func returningWaitsForTheTerminalsAgentToBeGone() async throws {
        let t = try await HandoffHarness()
        defer { t.h.cleanup() }
        let session = try await t.started()
        t.tmux.set { $0.panes[session.name] = [4_242] }
        t.processes.run(4_242, startedAt: TerminalHandoffTests.started)
        #expect(await t.open(session.id) == [])
        let running = [ProcessIdentity(pid: 4_242, pgid: 4_242, startedAt: TerminalHandoffTests.started)]
        #expect(await t.engine.handoffProcesses == [session.id: running])
        // The window goes, the agent in it does not, and cannot be killed.
        t.processes.set { $0.survivesKill = true }
        #expect(await t.comeBack(session.id) == returnError(.stillRunning))
        #expect(t.drive(session.id) == .terminal)
        // The tick sees no window, but the agent it ran is remembered: still no return.
        try await t.engine.reconcileSessions()
        #expect(t.drive(session.id) == .terminal)
        // Once it is gone, the tick returns the session.
        t.processes.end(4_242)
        try await t.engine.reconcileSessions()
        #expect(t.drive(session.id) == .structured)
        #expect(await t.engine.handoffProcesses.isEmpty)
    }

    @Test func aSessionEndedWhileItsTerminalClosedIsNotBroughtBack() async throws {
        let t = try await HandoffHarness()
        defer { t.h.cleanup() }
        let session = try await t.started()
        #expect(await t.open(session.id) == [])
        let events = await t.h.subscribe()
        let store = t.h.store
        t.tmux.set { $0.onKill = { try? store.removeSession(id: session.id) } }
        #expect(await t.comeBack(session.id) == [])
        #expect(await t.h.sessions().isEmpty)
        #expect(!events.events.contains { $0.updatedSession != nil })
        events.cancel()
    }

    @Test func retireInTerminalStateKillsTheWindow() async throws {
        let t = try await HandoffHarness()
        defer { t.h.cleanup() }
        let session = try await t.started()
        t.tmux.set { $0.panes[session.name] = [4_242] }
        t.processes.run(4_242, startedAt: TerminalHandoffTests.started)
        #expect(await t.open(session.id) == [])
        #expect(await t.engine.handle(.retire(sessionId: session.id)) == [])
        #expect(t.order.all.last == "tmux.kill-session")
        #expect(t.tmux.windows.isEmpty)
        #expect(await t.h.sessions().isEmpty)
        // What the engine kept about its window goes on the next tick.
        try await t.engine.reconcileSessions()
        #expect(await t.engine.handoffProcesses.isEmpty)
    }

    // MARK: The tick

    @Test func aTerminalThatEndedByItselfReturnsOnTheNextTick() async throws {
        let t = try await HandoffHarness()
        defer { t.h.cleanup() }
        let session = try await t.started()
        #expect(await t.open(session.id) == [])
        // While its window lives, a tick changes nothing.
        try await t.engine.reconcileSessions()
        #expect(t.drive(session.id) == .terminal)
        // The tick's list missed a window that tmux has when asked again: nothing changes.
        t.tmux.set { $0.listsHidingWindows = 1 }
        try await t.engine.reconcileSessions()
        #expect(t.drive(session.id) == .terminal)
        #expect(!t.steps.contains("tmux.kill-session"))
        // The user quit the agent in the terminal: its window is gone.
        t.tmux.set { $0.windows = [] }
        let events = await t.h.subscribe()
        #expect(try await t.engine.reconcileSessions() == [])
        #expect(t.drive(session.id) == .structured)
        #expect(await t.h.status(session.id) == .idle)
        #expect(await events.waitFor { $0.contains { $0.updatedSession?.drive == .structured } })
        #expect(t.h.recorder.specs.count == 1)
        events.cancel()
    }

    @Test func aWindowForASessionOctopodDrivesIsClosed() async throws {
        let log = DriveLog()
        let t = try await HandoffHarness(log: LogSink(write: log.sink))
        defer { t.h.cleanup() }
        let session = try await t.started()
        // Something started a window with the session's name. No hand-off leaves one.
        t.tmux.set { $0.windows = [session.name] }
        // tmux cannot say when asked again: nothing is decided this tick.
        t.tmux.set { $0.failingAfterLists = 1 }
        try await t.engine.reconcileSessions()
        #expect(t.tmux.windows == [session.name])
        // The window went between the tick's list and the look at it: nothing to close.
        t.tmux.set { $0.failingAfterLists = nil; $0.listsShowingExtra = (1, session.name); $0.windows = [] }
        try await t.engine.reconcileSessions()
        #expect(!t.steps.contains("tmux.kill-session"))
        t.tmux.set { $0.windows = [session.name] }
        try await t.engine.reconcileSessions()
        #expect(t.tmux.windows.isEmpty)
        #expect(t.drive(session.id) == .structured)
        #expect(await t.engine.liveSessionIds == [session.id])
        #expect(t.agents[0].stops == 0)
        #expect(log.contains("closed a terminal window"))
        // One that will not close is tried again on the next tick, and the agent stays.
        t.tmux.set { $0.windows = [session.name]; $0.killLeavesWindow = true }
        try await t.engine.reconcileSessions()
        #expect(t.drive(session.id) == .structured)
        #expect(log.contains("closing a stray terminal window failed"))
    }

    @Test func aTerminalReturnsEvenWhenTheOldSessionsCannotBeReconciled() async throws {
        let t = try await HandoffHarness()
        defer { t.h.cleanup() }
        let session = try await t.started()
        #expect(await t.open(session.id) == [])
        t.tmux.set { $0.windows = [] }
        // A session of the old engine that tmux no longer has, and a store that cannot end it.
        try t.h.addSession(id: "old", status: .idle)
        t.h.clock.advance(by: HostEngine.sessionStartGrace + 1)
        try t.h.breakTable("events")
        await #expect(throws: (any Error).self) { try await t.engine.reconcileSessions() }
        // The terminal returned all the same.
        #expect(t.drive(session.id) == .structured)
    }

    @Test func theTicksTidyIsNeverTakenForAnOpen() async throws {
        let t = try await HandoffHarness()
        defer { t.h.cleanup() }
        let session = try await t.started()
        // A stray window that will not close: the tick's tidy asks tmux again and again.
        // While it does, the user opens the session in a terminal.
        let harness = t
        let opened = Mutex<[ServerMessage]?>(nil)
        t.tmux.set { state in
            state.windows = [session.name]
            state.killLeavesWindow = true
            // tmux answers the tidy's kill only after the open has had its reply: the engine
            // is free while it waits for tmux, so the open runs inside the tidy.
            state.onKill = {
                let answered = DispatchSemaphore(value: 0)
                Task {
                    let reply = await harness.open(session.id)
                    opened.withLock { $0 = reply }
                    answered.signal()
                }
                _ = answered.wait(timeout: .now() + 30)
            }
        }
        try await t.engine.reconcileSessions()
        // It is told the session is busy: never an empty reply that reads as "opening".
        #expect(opened.withLock { $0 } == openError(.busy))
        #expect(t.drive(session.id) == .structured)
        #expect(await t.engine.handoffFlights.isEmpty)
    }

    // MARK: The invariant, from the agent's side

    @Test func nothingStartsAnAgentWhileTheTerminalHasTheConversation() async throws {
        let t = try await HandoffHarness()
        defer { t.h.cleanup() }
        let session = try await t.started()
        #expect(await t.open(session.id) == [])
        // Asked with what a caller read before the hand-off: tmux is the owner that answers.
        #expect(session.drive == .structured)
        await #expect(throws: AgentFailure.refused(HostEngine.inTerminalCode)) { try await t.engine.ensureRunning(session) }
        #expect(t.h.recorder.specs.count == 1)
        #expect(await t.engine.liveSessionIds.isEmpty)
        // A store that cannot say where the session is starts nothing either.
        #expect(await t.comeBack(session.id) == [])
        try t.h.store.rawDatabase.execute("ALTER TABLE sessions RENAME TO gone")
        await #expect(throws: AgentFailure.refused(HostEngine.storeCode)) { try await t.engine.refuseWhileInTerminal(session) }
    }

    @Test func anOrdinaryStartNeverNeedsTmux() async throws {
        let t = try await HandoffHarness()
        defer { t.h.cleanup() }
        // The host's start lists the old terminals (I7); nothing after it may ask tmux.
        let atStart = t.h.runner.calls.count
        // tmux cannot run at all: every call fails.
        t.tmux.set { $0.failing = ["list-sessions", "new-session", "kill-session", "list-panes"] }
        let session = try await t.started()
        #expect(await t.engine.liveSessionIds == [session.id])
        // Starting and running the agent asked tmux nothing.
        #expect(t.order.all.isEmpty)
        #expect(t.h.runner.calls.count == atStart)
        // A stopped agent starts again without it, too.
        await t.engine.stopAgent(of: session.id)
        _ = try await t.engine.ensureRunning(session)
        #expect(t.h.recorder.specs.count == 2)
        #expect(t.h.runner.calls.count == atStart)
        // Only the hand-off needs tmux, and it fails closed: the agent is left running.
        #expect(await t.open(session.id) == openError(.terminal))
        #expect(t.agents[1].stops == 0)
        #expect(t.drive(session.id) == .structured)
        #expect(await t.engine.liveSessionIds == [session.id])
    }

    @Test func aHostThatDiedMidOpenLeavesNothingToStartBeside() async throws {
        let t = try await HandoffHarness()
        defer { t.h.cleanup() }
        let session = try await t.started()
        await t.engine.stopAgent(of: session.id)
        // What an open stores before it starts its window, and a host that then died.
        try t.h.store.setDrive(.terminal, sessionId: session.id)
        await #expect(throws: AgentFailure.refused(HostEngine.inTerminalCode)) { try await t.engine.ensureRunning(session) }
        // With the window it was about to start, or without: the tick returns the session
        // only once no window is there.
        t.tmux.set { $0.windows = [session.name] }
        try await t.engine.reconcileSessions()
        #expect(t.drive(session.id) == .terminal)
        t.tmux.set { $0.windows = [] }
        try await t.engine.reconcileSessions()
        #expect(t.drive(session.id) == .structured)
        _ = try await t.engine.ensureRunning(try #require(try t.h.session(session.id)))
        #expect(t.h.recorder.specs.last?.conversation == .resume(id: HandoffHarness.conversation))
    }
}
