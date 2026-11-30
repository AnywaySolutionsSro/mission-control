import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// Opening a session in a terminal, and the proof that its agent is gone first.
@Suite(.timeLimit(.minutes(5))) struct HandoffEngineTests {
    // MARK: Open

    @Test func openingStopsTheDriverBeforeTmuxStarts() async throws {
        let t = try await HandoffHarness()
        defer { t.h.cleanup() }
        let session = try await t.started()
        let events = await t.h.subscribe()
        #expect(await t.open(session.id) == [])
        #expect(t.steps == ["driver.stop", "driver.exited", "tmux.new-session"])
        // tmux itself was asked once more, after the agent was gone, right before the window.
        #expect(t.order.all.suffix(3) == ["driver.exited", "tmux.list", "tmux.new-session"])
        #expect(t.tmux.commands.last?.suffix(5) == ["/opt/claude/bin/claude", "--resume", HandoffHarness.conversation, "--permission-mode", "default"])
        #expect(t.tmux.windows == [session.name])
        #expect(t.drive(session.id) == .terminal)
        #expect(await t.h.status(session.id) == .idle)
        #expect(await t.engine.liveSessionIds.isEmpty)
        #expect(await events.waitFor { $0.contains { $0.updatedSession?.drive == .terminal } })
        // The window runs in the session's folder with the session's PATH, and no API key.
        let call = try #require(t.h.runner.calls.last { $0.first == "new-session" })
        #expect(call.contains(t.h.projectPath))
        #expect(call.contains("PATH=/usr/bin:/bin"))
        #expect(!call.joined(separator: " ").contains("never-passed-on"))
        events.cancel()
    }

    @Test func codexOpensByItsThreadId() async throws {
        let t = try await HandoffHarness()
        defer { t.h.cleanup() }
        let session = try await t.started(agent: .codex)
        #expect(await t.open(session.id) == [])
        #expect(t.tmux.commands.last?.suffix(4) == ["/opt/codex/bin/codex", "resume", "--", HandoffHarness.conversation])
        #expect(t.drive(session.id) == .terminal)
    }

    @Test func aWorkingSessionIsNotOpenedWithoutTheUsersInterrupt() async throws {
        let t = try await HandoffHarness { $0[0].staysWorking = true }
        defer { t.h.cleanup() }
        let session = try await t.started()
        #expect(await t.open(session.id) == [.error("the session is working")])
        #expect(t.agents[0].stops == 0)
        #expect(t.steps.isEmpty)
        #expect(t.drive(session.id) == .structured)
        // A session waiting on an approval is in a turn too.
        _ = await t.engine.setStatus(of: session.id, to: .waitingOnMe)
        #expect(await t.open(session.id) == openError(.working))
        // With the user's yes the turn ends, with a notice, and the terminal opens.
        let record = try t.h.pendingDecision(for: session.id)
        #expect(await t.open(session.id, interrupt: true) == [])
        #expect(t.steps == ["driver.stop", "driver.exited", "tmux.new-session"])
        #expect(t.drive(session.id) == .terminal)
        #expect(await t.h.status(session.id) == .idle)
        #expect(try t.h.decision(record.id)?.status == .expired)
        #expect(await t.h.timelineItems(session.id).last?.kind == .notice(text: HostEngine.openedInTerminalNotice))
    }

    @Test func aRemoteClientNeedsPresenceToOpen() async throws {
        let t = try await HandoffHarness()
        defer { t.h.cleanup() }
        let session = try await t.started()
        let key = LaptopKey()
        let laptop = ClientOutbox()
        laptop.setPresence(.remote(key: key.raw))
        let now = t.h.clock.now
        #expect(await t.open(session.id, client: laptop) == [.error(PresenceGate.Refusal.missing.message)])
        // A proof for interrupting does not open without interrupting, nor one for another session.
        let interrupting = try key.proof(.openInTerminal(sessionId: session.id, interrupt: true), at: now)
        #expect(await t.open(session.id, client: laptop, proof: interrupting) == [.error(PresenceGate.Refusal.invalid.message)])
        let other = try key.proof(.openInTerminal(sessionId: "s-other", interrupt: false), at: now)
        #expect(await t.open(session.id, client: laptop, proof: other) == [.error(PresenceGate.Refusal.invalid.message)])
        let trust = try key.proof(.trust(sessionId: session.id), at: now)
        #expect(await t.open(session.id, client: laptop, proof: trust) == [.error(PresenceGate.Refusal.invalid.message)])
        let unenrolled = ClientOutbox()
        unenrolled.setPresence(.remote(key: nil))
        #expect(await t.open(session.id, client: unenrolled) == [.error(PresenceGate.Refusal.notEnrolled.message)])
        #expect(t.agents[0].stops == 0)
        #expect(t.steps.isEmpty)
        // The right proof opens it, once.
        let proof = try key.proof(.openInTerminal(sessionId: session.id, interrupt: false), at: now)
        #expect(await t.open(session.id, client: laptop, proof: proof) == [])
        #expect(t.drive(session.id) == .terminal)
        #expect(await t.comeBack(session.id) == [])
        #expect(await t.open(session.id, client: laptop, proof: proof) == [.error(PresenceGate.Refusal.replayed.message)])
        #expect(t.drive(session.id) == .structured)
    }

    @Test(arguments: ["", String(repeating: "s", count: 129), "no-such-session", "../s", "-s", "a\u{1B}[31m", "🙂\u{301}"])
    func aSessionIdNobodyHasChangesNothing(id: String) async throws {
        let t = try await HandoffHarness()
        defer { t.h.cleanup() }
        #expect(await t.open(id) == openError(.unknownSession))
        #expect(await t.comeBack(id) == returnError(.unknownSession))
        #expect(t.order.all.isEmpty)
    }

    @Test func repeatedOpensAreOneOpen() async throws {
        let t = try await HandoffHarness { $0[0].exitDelay = .milliseconds(300) }
        defer { t.h.cleanup() }
        let session = try await t.started()
        let first = Task { await t.open(session.id) }
        #expect(await eventually { await t.engine.handoffFlights[session.id] == .open })
        // A second press while the first is under way changes nothing and is no error.
        #expect(await t.open(session.id) == [])
        // The other direction waits its turn.
        #expect(await t.comeBack(session.id) == returnError(.busy))
        // Nothing may start an agent for the session meanwhile, whatever the store says yet.
        #expect(t.drive(session.id) == .structured)
        await #expect(throws: AgentFailure.refused(HostEngine.inTerminalCode)) { try await t.engine.refuseWhileInTerminal(session) }
        #expect(await first.value == [])
        #expect(await t.engine.handoffFlights.isEmpty)
        // Nor does one for a session already there.
        #expect(await t.open(session.id) == [])
        #expect(t.agents[0].stops == 1)
        #expect(t.tmux.commands.count == 1)
        #expect(t.h.recorder.specs.count == 1)
    }

    @Test func whatCannotBeOpenedLeavesTheAgentRunning() async throws {
        let t = try await HandoffHarness()
        defer { t.h.cleanup() }
        // No turn yet: the agent has no conversation a terminal could resume.
        let fresh = try await t.h.start()
        #expect(await t.open(fresh) == openError(.noConversation))
        _ = await t.engine.handle(.retire(sessionId: fresh))
        let session = try await t.started()
        let before = t.steps
        // tmux cannot say what it has.
        t.tmux.set { $0.failing = ["list-sessions"] }
        #expect(await t.open(session.id) == openError(.terminal))
        // A window is already there.
        t.tmux.set { $0.failing = []; $0.windows = [session.name] }
        #expect(await t.open(session.id) == openError(.alreadyOpen))
        t.tmux.set { $0.windows = [] }
        // The store cannot say where the session runs.
        try t.h.store.rawDatabase.execute("ALTER TABLE sessions RENAME COLUMN working_directory TO moved")
        #expect(await t.open(session.id) == openError(.launch))
        try t.h.store.rawDatabase.execute("ALTER TABLE sessions RENAME COLUMN moved TO working_directory")
        // Another session stores the same conversation: it is nobody's to hand over.
        let twin = try t.h.addSession(id: "twin", status: .idle).with(drive: .structured)
        try t.h.store.upsert(twin)
        try t.h.store.setConversation(HandoffHarness.conversation, sessionId: "twin")
        #expect(await t.open("twin") == openError(.noConversation))
        try t.h.store.removeSession(id: "twin")
        // A session stored without a drive reads as a driven one: with no conversation
        // yet, it has nothing to hand over.
        try t.h.addSession(id: "old", status: .idle)
        #expect(await t.open("old") == openError(.noConversation))
        #expect(t.agents[1].stops == 0)
        #expect(t.steps == before)
        #expect(await t.engine.liveSessionIds == [session.id])
        #expect(t.drive(session.id) == .structured)
    }

    @Test func aStoreThatFailsHandsNothingOver() async throws {
        let t = try await HandoffHarness()
        defer { t.h.cleanup() }
        let session = try await t.started()
        try t.h.store.rawDatabase.execute("ALTER TABLE sessions RENAME TO gone")
        #expect(await t.open(session.id) == openError(.store))
        #expect(await t.comeBack(session.id) == returnError(.store))
        // The tick leaves terminals alone when it cannot read the sessions.
        await t.engine.reconcileTerminals(live: [])
        try t.h.store.rawDatabase.execute("ALTER TABLE gone RENAME TO sessions")
        // The session's conversation cannot be read.
        try t.h.store.rawDatabase.execute("ALTER TABLE sessions RENAME COLUMN conversation_id TO moved")
        #expect(await t.open(session.id) == openError(.store))
        #expect(t.agents[0].stops == 0)
        #expect(t.steps.isEmpty)
    }

    @Test func aWindowThatCannotStartLeavesTheSessionDrivenAndIdle() async throws {
        let t = try await HandoffHarness { $0[0].staysWorking = true }
        defer { t.h.cleanup() }
        let session = try await t.started()
        t.tmux.set { $0.failing = ["new-session"] }
        #expect(await t.open(session.id, interrupt: true) == openError(.terminal))
        // The agent was stopped for it: the session says so, and resumes on the next input.
        #expect(t.drive(session.id) == .structured)
        #expect(await t.h.status(session.id) == .idle)
        #expect(t.tmux.windows.isEmpty)
        #expect(await t.engine.handoffFlights.isEmpty)
        t.tmux.set { $0.failing = [] }
        _ = try await t.engine.ensureRunning(try #require(try t.h.session(session.id)))
        #expect(t.h.recorder.specs.last?.conversation == .resume(id: HandoffHarness.conversation))
    }

    @Test func aFailedOpenThatMayHaveLeftAWindowKeepsTheSessionInATerminal() async throws {
        let log = DriveLog()
        let t = try await HandoffHarness(log: LogSink(write: log.sink))
        defer { t.h.cleanup() }
        let session = try await t.started()
        // The start fails, and then tmux cannot say whether a window is there.
        t.tmux.set { $0.failing = ["new-session"]; $0.failingAfterLists = 2 }
        #expect(await t.open(session.id) == openError(.terminal))
        // Not seen to be gone: the session is not handed back, and nothing starts beside it.
        #expect(t.drive(session.id) == .terminal)
        #expect(log.contains("may still be there"))
        await #expect(throws: AgentFailure.refused(HostEngine.inTerminalCode)) { try await t.engine.ensureRunning(session) }
        #expect(t.h.recorder.specs.count == 1)
        // Once tmux answers and has no window, the tick returns the session.
        t.tmux.set { $0 = HandoffTmux.State() }
        try await t.engine.reconcileSessions()
        #expect(t.drive(session.id) == .structured)
    }

    @Test func aTurnThatBeganWhileTheOpenWasCheckedNeedsTheUsersYes() async throws {
        let t = try await HandoffHarness()
        defer { t.h.cleanup() }
        let session = try await t.started()
        // Idle when the open arrived; a turn starts while tmux is asked about the window.
        let engine = t.engine
        let store = t.h.store
        t.tmux.set { $0.onList = { try? store.upsert(session.with(status: .working, lastActivity: session.lastActivity)) } }
        #expect(await t.open(session.id) == openError(.working))
        #expect(t.agents[0].stops == 0)
        #expect(t.drive(session.id) == .structured)
        // The conversation changed meanwhile: what was checked is not what would be resumed.
        t.tmux.set { $0.onList = { try? store.setConversation("00000000-0000-4000-8000-0000000000c9", sessionId: session.id) } }
        _ = await engine.setStatus(of: session.id, to: .idle)
        #expect(await t.open(session.id) == openError(.noConversation))
        // The store stopped answering meanwhile.
        t.tmux.set { $0.onList = { try? store.rawDatabase.execute("ALTER TABLE sessions RENAME TO gone") } }
        #expect(await t.open(session.id) == openError(.store))
        try store.rawDatabase.execute("ALTER TABLE gone RENAME TO sessions")
        // The session went meanwhile.
        t.tmux.set { $0.onList = { try? store.removeSession(id: session.id) } }
        #expect(await t.open(session.id) == openError(.ended))
        #expect(t.agents[0].stops == 0)
        #expect(!t.steps.contains("tmux.new-session"))
    }

    @Test func aSessionEndedWhileItsWindowOpenedKeepsNoWindow() async throws {
        let t = try await HandoffHarness()
        defer { t.h.cleanup() }
        let session = try await t.started()
        // The session goes while tmux starts the window.
        let store = t.h.store
        t.tmux.set { $0.onStart = { try? store.removeSession(id: session.id) } }
        #expect(await t.open(session.id) == openError(.ended))
        #expect(t.tmux.windows.isEmpty)
        #expect(t.order.all.suffix(3) == ["tmux.new-session", "tmux.kill-session", "tmux.list"])
        #expect(await t.engine.handoffProcesses.isEmpty)
    }

    @Test func aDriveThatCannotBeStoredKeepsNoWindow() async throws {
        let log = DriveLog()
        let t = try await HandoffHarness(log: LogSink(write: log.sink))
        defer { t.h.cleanup() }
        let session = try await t.started()
        // The store stops taking writes while tmux starts the window.
        let h = t.h
        t.tmux.set { $0.onStart = { try? h.breakTable("sessions"); try? h.breakUpdates("sessions") } }
        #expect(await t.open(session.id) == openError(.store))
        #expect(t.tmux.windows.isEmpty)
        #expect(await t.engine.handoffProcesses.isEmpty)
        // It could not take "driven here" back either: the session reads as in a terminal
        // that has no window, nothing is started beside it, and the tick returns it.
        #expect(t.drive(session.id) == .terminal)
        #expect(log.contains("stays marked as in a terminal"))
        try h.store.rawDatabase.execute("DROP TRIGGER fail_sessions")
        try h.store.rawDatabase.execute("DROP TRIGGER fail_update_sessions")
        try await t.engine.reconcileSessions()
        #expect(t.drive(session.id) == .structured)
    }

    @Test func aDriveThatCannotBeStoredOpensNoWindow() async throws {
        let t = try await HandoffHarness { $0[0].staysWorking = true }
        defer { t.h.cleanup() }
        let session = try await t.started()
        // Status changes still store; the drive does not.
        try t.h.store.rawDatabase.execute(
            "CREATE TRIGGER no_drive BEFORE UPDATE OF drive ON sessions WHEN NEW.drive = 'terminal' AND OLD.status = 'idle' BEGIN SELECT RAISE(ABORT, 'broken'); END")
        #expect(await t.open(session.id, interrupt: true) == openError(.store))
        #expect(!t.steps.contains("tmux.new-session"))
        #expect(t.drive(session.id) == .structured)
    }

    @Test func aSessionEndedWhileItsAgentStoppedOpensNoWindow() async throws {
        // The session goes right after its agent's exit was handled, before the open goes on.
        let afterExit = Mutex<(@Sendable () -> Void)?>(nil)
        let t = try await HandoffHarness(log: LogSink { line in
            if line.contains("exited (requested)") { afterExit.withLock { $0 }?() }
        })
        defer { t.h.cleanup() }
        let session = try await t.started()
        let store = t.h.store
        afterExit.withLock { $0 = { try? store.removeSession(id: session.id) } }
        #expect(await t.open(session.id) == openError(.ended))
        #expect(t.steps == ["driver.stop", "driver.exited"])
        #expect(t.tmux.windows.isEmpty)
    }

    @Test func endingASessionWaitsForItsHandoff() async throws {
        let t = try await HandoffHarness { $0[0].exitDelay = .milliseconds(200) }
        defer { t.h.cleanup() }
        let session = try await t.started()
        let opening = Task { await t.open(session.id) }
        #expect(await eventually { t.agents[0].stops >= 1 })
        // The hand-off owns the agent and the window until it is over: ending waits its turn.
        #expect(await t.engine.handle(.retire(sessionId: session.id)) == [HostEngine.handoffError(.busy)])
        #expect(await opening.value == [])
        #expect(t.agents[0].stops == 1)
        #expect(t.drive(session.id) == .terminal)
        // Afterwards it ends the session, and the window goes with it.
        #expect(await t.engine.handle(.retire(sessionId: session.id)) == [])
        #expect(t.tmux.windows.isEmpty)
        #expect(await t.h.sessions().isEmpty)
    }

    // MARK: Proof of exit

    @Test func anAgentNotSeenToExitOpensNoTerminal() async throws {
        let log = DriveLog()
        let t = try await HandoffHarness(log: LogSink(write: log.sink)) { $0[0].endsWithoutExit = true }
        defer { t.h.cleanup() }
        let session = try await t.started()
        let record = try t.h.pendingDecision(for: session.id)
        // `stop()` returned an exit, and the events ended: neither proves the agent is gone.
        #expect(await t.open(session.id) == openError(.notStopped))
        #expect(t.steps == ["driver.stop"])
        #expect(t.tmux.windows.isEmpty)
        #expect(t.drive(session.id) == .structured)
        #expect(await t.h.status(session.id) == .interrupted)
        #expect(try t.h.decision(record.id)?.status == .expired)
        #expect(await t.h.timelineItems(session.id).last?.kind == .notice(text: HostEngine.lostContactNotice))
        #expect(log.contains("was not seen to exit"))
        // Its agent may still run: nothing is started in its place, in a terminal or here.
        #expect(await t.engine.liveSessionIds.isEmpty)
        #expect(await t.open(session.id) == openError(.notStopped))
        let current = try #require(try t.h.session(session.id))
        await #expect(throws: AgentFailure.refused(HostEngine.unreachableCode)) { try await t.engine.ensureRunning(current) }
        #expect(t.h.recorder.specs.count == 1)
    }

    @Test func anAgentWhoseBrokerWasLostOpensNoTerminal() async throws {
        let t = try await HandoffHarness(brokerGone: true)
        defer { t.h.cleanup() }
        let session = try await t.started()
        // The agent's `exited` arrives, but its broker is gone: the exit says nothing.
        #expect(await t.open(session.id) == openError(.notStopped))
        #expect(t.steps == ["driver.stop", "driver.exited"])
        #expect(t.tmux.windows.isEmpty)
        #expect(await t.h.status(session.id) == .interrupted)
        #expect(await t.h.timelineItems(session.id).map(\.kind).filter { $0 == .notice(text: HostEngine.lostContactNotice) }.count == 1)
    }

    @Test func anAgentWhoseBrokerCannotBeReachedOpensNoTerminal() async throws {
        let t = try await HandoffHarness(brokerGone: true, lostWith: .unreachable)
        defer { t.h.cleanup() }
        let session = try await t.started()
        // Its `exited` came over a broker that cannot be reached: contact is lost, said once.
        #expect(await t.open(session.id) == openError(.notStopped))
        #expect(t.tmux.windows.isEmpty)
        #expect(await t.h.status(session.id) == .interrupted)
        #expect(await t.h.timelineItems(session.id).map(\.kind).filter { $0 == .notice(text: HostEngine.lostContactNotice) }.count == 1)
    }

    @Test func aDriverThatReportsItsBrokerLostOpensNoTerminal() async throws {
        let t = try await HandoffHarness { $0[0].failure = .gone }
        defer { t.h.cleanup() }
        let session = try await t.started()
        // `exited` was handled, but the driver says its broker was lost: the agent may run on.
        #expect(await t.open(session.id) == openError(.notStopped))
        #expect(t.steps == ["driver.stop", "driver.exited"])
        #expect(t.tmux.windows.isEmpty)
        #expect(await t.h.status(session.id) == .interrupted)
        let current = try #require(try t.h.session(session.id))
        await #expect(throws: AgentFailure.refused(HostEngine.unreachableCode)) { try await t.engine.ensureRunning(current) }
    }

    @Test func anAgentSomebodyElseIsStoppingIsGoneBeforeTheWindowStarts() async throws {
        let t = try await HandoffHarness { $0[0].exitDelay = .milliseconds(200) }
        defer { t.h.cleanup() }
        let session = try await t.started()
        // The agent was taken out of the registry and is being stopped; it takes a moment.
        let engine = t.engine
        let stopping = Task { await engine.stopAgent(of: session.id) }
        #expect(await eventually { t.agents[0].stops == 1 })
        #expect(await t.engine.liveSessionIds.isEmpty)
        // The registry has nothing, but the open waits until that agent's last event was handled.
        #expect(await t.open(session.id) == [])
        #expect(t.steps == ["driver.stop", "driver.exited", "tmux.new-session"])
        await stopping.value
    }

    @Test func aSessionThatIsBeingEndedIsNotHandedOver() async throws {
        let t = try await HandoffHarness { $0[0].exitDelay = .milliseconds(200) }
        defer { t.h.cleanup() }
        let session = try await t.started()
        let engine = t.engine
        let ending = Task { await engine.handle(.retire(sessionId: session.id)) }
        #expect(await eventually { t.agents[0].stops == 1 })
        // Its agent is being stopped for the end: no terminal opens for it, and none returns.
        #expect(await t.open(session.id) == openError(.ended))
        #expect(await t.comeBack(session.id) == returnError(.ended))
        #expect(await ending.value == [])
        #expect(!t.steps.contains("tmux.new-session"))
        #expect(await t.h.sessions().isEmpty)
    }

    /// An open that waits for a launch which then fails after `start()`: `spawn` stops that
    /// driver itself. `exits` says whether the driver's `exited` is ever read.
    private func openBesideAFailedLaunch(exits: Bool) async throws -> (HandoffHarness, SessionInfo, [ServerMessage], DriveLog) {
        let log = DriveLog()
        let t = try await HandoffHarness(identified: true, log: LogSink(write: log.sink)) { agents in
            agents[1].holdsStart = true
            agents[1].endsWithoutExit = !exits
        }
        let session = try await t.started()
        await t.engine.stopAgent(of: session.id)
        // The next launch's process cannot be recorded (the process table has no program
        // for it): the launch fails after its agent started.
        t.transportIdentity.set(ProcessIdentity(pid: 4_242, pgid: 4_242, startedAt: TerminalHandoffTests.started))
        let engine = t.engine
        let launch = Task { try? await engine.ensureRunning(session) }
        #expect(await eventually { t.agents[1].startEntered })
        let opening = Task { await t.open(session.id) }
        #expect(await eventually { log.contains("waits for its agent to finish starting") })
        t.agents[1].release()
        let reply = await opening.value
        #expect(await launch.value == nil)
        #expect(t.agents[1].stops == 1)
        #expect(await t.engine.liveSessionIds.isEmpty)
        return (t, session, reply, log)
    }

    @Test func aFailedLaunchWhoseAgentWasNotSeenToExitOpensNoTerminal() async throws {
        let (t, session, reply, log) = try await openBesideAFailedLaunch(exits: false)
        defer { t.h.cleanup() }
        // `stop()` returned, the registry is empty, and the agent may still run.
        #expect(reply == openError(.notStopped))
        #expect(!t.steps.contains("tmux.new-session"))
        #expect(t.tmux.windows.isEmpty)
        #expect(t.drive(session.id) == .structured)
        #expect(log.contains("failed launch"))
        // Nothing is started in its place here either.
        await #expect(throws: AgentFailure.refused(HostEngine.unreachableCode)) { try await t.engine.ensureRunning(session) }
        #expect(await t.open(session.id) == openError(.notStopped))
    }

    @Test func aFailedLaunchWhoseAgentWasSeenToExitLeavesTheWayFree() async throws {
        let (t, session, reply, _) = try await openBesideAFailedLaunch(exits: true)
        defer { t.h.cleanup() }
        #expect(reply == [])
        // The window started after that agent's `exited` was read.
        #expect(t.steps.suffix(3) == ["driver.stop", "driver.exited", "tmux.new-session"])
        #expect(t.drive(session.id) == .terminal)
    }

    @Test func aStoppedDriverIsGoneOnlyWithItsOwnExit() async throws {
        let t = try await HandoffHarness()
        defer { t.h.cleanup() }
        let order = OrderLog()
        // Its `exited` arrives after the stop.
        #expect(await t.engine.stopUnregistered(HandoffAgent(order: order), exited: false))
        // Its events end without one.
        let silent = HandoffAgent(order: order)
        silent.endsWithoutExit = true
        #expect(await !t.engine.stopUnregistered(silent, exited: false))
        // Read by the caller already: nothing more is waited for.
        #expect(await t.engine.stopUnregistered(silent, exited: true))
        // Its events never end: the wait is bounded.
        let hanging = HandoffAgent(order: order)
        hanging.exitDelay = .seconds(3_600)
        #expect(await !t.engine.stopUnregistered(hanging, exited: false, within: .milliseconds(50)))
        // It exited, but its broker was lost: the exit says nothing.
        let lost = HandoffAgent(order: order)
        lost.failure = .gone
        #expect(await !t.engine.stopUnregistered(lost, exited: true))
    }

    @Test func anExitOfAnotherLaunchIsNoProof() async throws {
        let t = try await HandoffHarness()
        defer { t.h.cleanup() }
        let session = try await t.started()
        // Only the launch an open is stopping is recorded, and only while it is watched.
        await t.engine.noteExitHandled(of: session.id, generation: 1)
        #expect(await t.engine.handoffExitWatch.isEmpty)
        await t.engine.watchExit(of: session.id, generation: 7)
        await t.engine.noteExitHandled(of: session.id, generation: 6)
        await t.engine.noteExitHandled(of: session.id, generation: nil)
        await t.engine.noteExitHandled(of: "another", generation: 7)
        #expect(await t.engine.handoffExitWatch[session.id]?.seen == false)
        await t.engine.noteExitHandled(of: session.id, generation: 7)
        #expect(await t.engine.handoffExitWatch[session.id]?.seen == true)
    }

    @Test func anAgentThatIsStillStartingIsWaitedForAndStopped() async throws {
        let log = DriveLog()
        let t = try await HandoffHarness(log: LogSink(write: log.sink))
        defer { t.h.cleanup() }
        let session = try await t.started()
        #expect(await t.open(session.id) == [])
        #expect(await t.comeBack(session.id) == [])
        // A launch is under way when the open arrives: it finishes, and its agent is stopped.
        let current = try #require(try t.h.session(session.id))
        t.agents[1].holdsStart = true
        let launch = Task { try? await t.engine.ensureRunning(current) }
        #expect(await eventually { t.agents[1].startEntered })
        let opening = Task { await t.open(session.id) }
        // The open says when it has reached the launch and waits for it, before it takes
        // the session: the launch is not refused half-way.
        #expect(await eventually { log.contains("waits for its agent to finish starting") })
        #expect(await t.engine.handoffFlights.isEmpty)
        #expect(t.agents[1].stops == 0)
        t.agents[1].release()
        #expect(await opening.value == [])
        _ = await launch.value
        #expect(t.agents[1].stops == 1)
        #expect(t.steps.suffix(3) == ["driver.stop", "driver.exited", "tmux.new-session"])
        #expect(t.drive(session.id) == .terminal)
        #expect(await t.engine.liveSessionIds.isEmpty)
    }
}
