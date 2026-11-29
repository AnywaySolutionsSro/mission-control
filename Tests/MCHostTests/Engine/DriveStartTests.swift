import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// Starting a session's agent: the launch, its handshake and its conversation.
@Suite struct DriveStartTests {
    // MARK: Starting

    @Test func startingASessionSpawnsHandshakesAndSendsThePrompt() async throws {
        let h = try await EngineHarness(scripts: ["claude": .fixture("claude/turn")])
        defer { h.cleanup() }
        let id = try await h.start(prompt: "Reply with the word hi")
        #expect(await eventually { await h.status(id) == .idle })
        let session = try #require(await h.sessions().first)
        #expect(session.drive == .structured)
        #expect(session.id == DriveScripts.sessionId(1))
        let spec = try #require(h.recorder.specs.first)
        #expect(h.recorder.specs.count == 1)
        #expect(spec.conversation == .new(id: session.id))
        #expect(spec.workingDirectory.path == h.project)
        #expect(spec.executable.path == "/opt/claude/bin/claude")
        #expect(spec.folderTrusted)
        // `demo` has a `.git` entry: it is the repository the session works in.
        #expect(spec.gitRoot?.path == h.project)
        #expect(HostEngine.gitRoot(of: h.base.path) == nil)
        // The app's environment, scrubbed: no API key reaches an agent.
        #expect(spec.environment["ANTHROPIC_API_KEY"] == nil)
        #expect(spec.environment["PATH"] == "/usr/bin:/bin")
        let kinds = await h.timelineItems(id).map(\.kind)
        #expect(kinds.contains(.userMessage(text: "Reply with the word hi")))
        #expect(kinds.contains(.assistantText(text: "hi")))
        #expect(h.transport?.unmetExpectations == [])
        // The conversation has a turn now: it is stored, and the next launch resumes it.
        #expect(try h.store.launch(sessionId: id)?.conversationId == id)
        #expect(try h.store.launch(sessionId: id)?.launchedVersion == "2.1.332")
        #expect(await h.engine.liveSessionIds == [id])
    }

    @Test func aSessionWithoutAPromptWaitsIdleOnANewConversation() async throws {
        let h = try await EngineHarness(scripts: DriveScripts.idle)
        defer { h.cleanup() }
        let events = await h.subscribe()
        let id = try await h.start()
        #expect(await h.status(id) == .idle)
        #expect(h.transport?.written.count == 1)
        // No turn yet: the agent may have nothing on disk, so nothing is stored to resume.
        #expect(try h.store.launch(sessionId: id)?.conversationId == nil)
        #expect(try h.store.launchRecord(sessionId: id)?.workingDirectory == h.project)
        #expect(events.events.compactMap(\.updatedSession).first?.status == .working)
        events.cancel()
    }

    @Test func aFailedHandshakeRollsTheSessionBack() async throws {
        let h = try await EngineHarness(scripts: ["claude": AgentScript(steps: [.expectAny(capture: [:]), .exit(1, stderr: "boom")])])
        defer { h.cleanup() }
        let events = await h.subscribe()
        let reply = await h.engine.handle(.startSession(projectPath: h.project, prompt: "hi there", permissionMode: .rules, agent: .claude))
        #expect(reply == [.error("could not start session")])
        #expect(await h.sessions().isEmpty)
        #expect(h.recorder.stops >= 1)
        #expect(await h.engine.liveSessionIds.isEmpty)
        #expect(await events.waitFor { $0.contains(.sessionRemoved(id: DriveScripts.sessionId(1))) })
        events.cancel()
    }

    @Test func aStartFailureTheUserCanActOnSaysSo() async throws {
        let (billed, old, mute) = (StubAgent(), StubAgent(), StubAgent())
        billed.startFailure = .apiKeyInUse
        old.startFailure = .versionUnsupported(found: "2.0.0", supported: "2.1.332 or newer")
        mute.sendFailure = .timedOut("write")
        let h = try await stubHarness([billed, old, mute])
        defer { h.cleanup() }
        let start = ClientMessage.startSession(projectPath: h.project, prompt: "hi there", permissionMode: .rules, agent: .claude)
        #expect(await h.engine.handle(start) == [.error("could not start session: This session would bill an API key, so it was stopped.")])
        #expect(await h.engine.handle(start) == [
            .error("could not start session: This version of the agent is not supported. Octopod supports 2.1.332 or newer.")
        ])
        // The agent started, then did not take the prompt: it is stopped with the session.
        #expect(await h.engine.handle(start) == [.error("could not start session")])
        #expect(mute.calls.stops == 1)
        // A fourth start finds no driver at all.
        #expect(await h.engine.handle(start) == [.error("could not start session")])
        #expect(await h.sessions().isEmpty)
    }

    @Test func aSessionThatCannotBeAnnouncedIsRolledBack() async throws {
        let stub = StubAgent()
        let h = try await stubHarness([stub])
        defer { h.cleanup() }
        try h.breakTable("events")
        let reply = await h.engine.handle(.startSession(projectPath: h.project, prompt: nil, permissionMode: .rules, agent: .claude))
        #expect(reply == [.error("could not start session")])
        #expect(await h.sessions().isEmpty)
        #expect(stub.calls.starts == 0)
    }

    @Test func aSessionThatCannotBeStoredIsNotStarted() async throws {
        let stub = StubAgent()
        let h = try await stubHarness([stub])
        defer { h.cleanup() }
        try h.breakTable("sessions")
        let reply = await h.engine.handle(.startSession(projectPath: h.project, prompt: nil, permissionMode: .rules, agent: .claude))
        #expect(reply == [.error("could not start session")])
        #expect(stub.calls.starts == 0)
    }

    @Test func requestsAreValidatedBeforeAnythingStarts() async throws {
        let h = try EngineHarness()
        defer { h.cleanup() }
        func start(_ agent: AgentKind, project: String? = nil, prompt: String? = nil) async -> [ServerMessage] {
            await h.engine.handle(.startSession(projectPath: project ?? h.project, prompt: prompt, permissionMode: .rules, agent: agent))
        }
        #expect(await start(.unknown) == [.error("unknown agent")])
        #expect(await start(.codex) == [.error("codex not found")])
        #expect(await start(.claude, project: "/etc") == [.error("unknown project")])
        #expect(await start(.claude, prompt: String(repeating: "x", count: HostEngine.maxTextBytes + 1)) != [])
        #expect(h.recorder.specs.isEmpty)
        #expect(await h.sessions().isEmpty)
    }

    @Test func secondStartForTheSameSessionIsRefused() async throws {
        let stub = StubAgent()
        stub.holdsStart = true
        let drivers = StubDrivers([stub, StubAgent()])
        let h = try await EngineHarness(scripts: [:], drivers: drivers.drivers)
        defer { h.cleanup() }
        let session = try h.addSession(status: .idle)
        let first = Task { try await h.engine.ensureRunning(session) }
        #expect(await eventually { stub.startEntered })
        let second = Task { try await h.engine.ensureRunning(session) }
        try await Task.sleep(for: .milliseconds(50))
        stub.release()
        _ = try await (first.value, second.value)
        // One spawn for both callers, and a third gets the live agent.
        #expect(h.recorder.specs.count == 1)
        _ = try await h.engine.ensureRunning(session)
        #expect(drivers.launched.count == 1)
        #expect(stub.calls.starts == 1)
    }

    @Test func aSessionEndedWhileItsAgentStartsGetsNoAgent() async throws {
        let stub = StubAgent()
        stub.holdsStart = true
        let h = try await stubHarness([stub])
        defer { h.cleanup() }
        let session = try h.addSession(status: .idle)
        let launch = Task { try await h.engine.ensureRunning(session) }
        #expect(await eventually { stub.startEntered })
        try h.store.removeSession(id: session.id)
        stub.release()
        await #expect(throws: AgentFailure.refused(HostEngine.sessionEndedCode)) { try await launch.value }
        #expect(stub.calls.stops == 1)
        #expect(await h.engine.liveSessionIds.isEmpty)
    }

    @Test func nothingStartsForATerminalSessionOrAnAgentWithoutAnExecutable() async throws {
        let h = try EngineHarness()
        defer { h.cleanup() }
        let terminal = try h.addSession(id: "t-1", status: .idle).with(drive: .terminal)
        await #expect(throws: AgentFailure.refused(HostEngine.inTerminalCode)) { try await h.engine.ensureRunning(terminal) }
        let codex = try h.addSession(id: "c-1", status: .idle, agent: .codex)
        await #expect(throws: AgentFailure.unsupported("codex not found")) { try await h.engine.ensureRunning(codex) }
        let unknown = try h.addSession(id: "u-1", status: .idle, agent: .unknown)
        await #expect(throws: AgentFailure.unsupported("unknown agent")) { try await h.engine.ensureRunning(unknown) }
        #expect(h.recorder.specs.isEmpty)
    }

    @Test func aStoredConversationIsCheckedBeforeItIsResumed() async throws {
        let h = try await stubHarness([StubAgent(), StubAgent()])
        defer { h.cleanup() }
        let conversation = "11111111-1111-4111-8111-111111111111"
        let first = try h.addSession(id: "a", status: .idle)
        let second = try h.addSession(id: "b", status: .idle)
        let odd = try h.addSession(id: "c", status: .idle)
        try h.store.setConversation(conversation, sessionId: "a")
        try h.store.setConversation(conversation.uppercased(), sessionId: "b")
        try h.store.setConversation("--dangerous", sessionId: "c")
        // The older session owns the conversation; the newer one is refused, as is an id that is none.
        await #expect(throws: AgentFailure.refused(HostEngine.conversationInUseCode)) { try await h.engine.ensureRunning(second) }
        await #expect(throws: AgentFailure.refused(HostEngine.conversationIdCode)) { try await h.engine.ensureRunning(odd) }
        _ = try await h.engine.ensureRunning(first)
        #expect(h.recorder.specs.map(\.conversation) == [.resume(id: conversation)])
    }

    @Test func aStoreThatCannotAnswerStartsNothing() async throws {
        let stub = StubAgent()
        let h = try await stubHarness([stub])
        defer { h.cleanup() }
        let session = try h.addSession(status: .idle)
        try h.store.rawDatabase.execute("ALTER TABLE sessions RENAME COLUMN launch_model TO gone")
        await #expect(throws: AgentFailure.refused(HostEngine.storeCode)) { try await h.engine.ensureRunning(session) }
        await #expect(throws: AgentFailure.refused(HostEngine.storeCode)) {
            _ = try await h.engine.launchSpec(for: session, conversation: .new(id: session.id))
        }
        #expect(stub.calls.starts == 0)
    }

    @Test func theLaunchRepeatsWhatTheSessionWasStartedWith() async throws {
        let h = try await stubHarness([StubAgent()])
        defer { h.cleanup() }
        let session = try h.addSession(status: .idle)
        try h.store.saveLaunch(LaunchRecord(
            sessionId: session.id, agent: .claude, conversationId: nil, model: "opus", effort: "high",
            workingDirectory: h.base.appendingPathComponent("wt").path))
        let spec = try await h.engine.launchSpec(for: session, conversation: .new(id: session.id))
        #expect(spec.model == "opus")
        #expect(spec.effort == "high")
        #expect(spec.workingDirectory.path == h.base.appendingPathComponent("wt").path)
        #expect(spec.mode == .rules)
        // A session that is not stored has nothing to launch from, and no agent to let go of.
        let gone = SessionInfo(id: "gone", name: "n", projectPath: h.project, status: .idle, lastActivity: h.clock.now, task: nil)
        await #expect(throws: AgentFailure.refused(HostEngine.sessionEndedCode)) {
            _ = try await h.engine.launchSpec(for: gone, conversation: .new(id: "gone"))
        }
        await h.engine.dropAgent(of: "gone")
        try h.store.saveLaunch(LaunchRecord(sessionId: session.id, agent: .claude, conversationId: nil, workingDirectory: "relative"))
        await #expect(throws: AgentFailure.launchFailed("working directory")) {
            _ = try await h.engine.launchSpec(for: session, conversation: .new(id: session.id))
        }
    }

    @Test func agentsGetTheLoginShellsPathCleaned() async throws {
        let h = try EngineHarness(sessionPath: { "/login/bin:/usr/bin" })
        defer { h.cleanup() }
        let session = try h.addSession(status: .idle)
        let spec = try await h.engine.launchSpec(for: session, conversation: .new(id: session.id))
        #expect(spec.environment["PATH"] == SessionPath.cleaned("/login/bin:/usr/bin"))
        #expect(spec.environment["HOME"] == h.base.appendingPathComponent("home").path)
    }

    // MARK: The handshake

    @Test func theHandshakeBindsTheConversationAndKeepsTheUsersMode() async throws {
        let stub = StubAgent()
        let conversation = "22222222-2222-4222-8222-222222222222"
        stub.conversation = conversation
        stub.mode = .plan
        let h = try await stubHarness([stub])
        defer { h.cleanup() }
        let id = try await h.start(agent: .codex, mode: .acceptEdits)
        #expect(await eventually { await h.sessions().first?.model == "opus" })
        // The mode is the user's choice. What the agent says it runs with is kept apart.
        #expect(await h.sessions().first?.permissionMode == .acceptEdits)
        #expect(await h.engine.agentMode(of: id) == .plan)
        #expect(try h.store.launch(sessionId: id)?.launchedVersion == "2.1.332")
        // Bound for the live session, stored once the agent has taken a message for it.
        #expect(try h.store.launch(sessionId: id)?.conversationId == nil)
        stub.emit(.turnStarted(id: "t1"))
        #expect(await eventually { (try? h.store.launch(sessionId: id)?.conversationId) == conversation })
        stub.emit(.turnStarted(id: "t2"))
        stub.emit(.turnEnded(TurnEnd(outcome: .completed, startedByAgent: false)))
        stub.emit(.exited(endedExit))
        #expect(await eventually { await h.status(id) == .interrupted })
        #expect(try h.store.launch(sessionId: id)?.conversationId == conversation)
        #expect(await h.engine.agentMode(of: id) == nil)
    }

    @Test func aPromptTheAgentTookStoresTheConversationBeforeAnyTurnIsReported() async throws {
        let stub = StubAgent()
        let h = try await stubHarness([stub])
        defer { h.cleanup() }
        let id = try await h.start(prompt: "do the thing")
        // No `turnStarted` yet: a host that died here would still resume, not start afresh.
        #expect(stub.calls.sends == ["do the thing"])
        #expect(try h.store.launch(sessionId: id)?.conversationId == id)
    }

    @Test func aConversationAnotherSessionHoldsIsRefusedBeforeTheSessionChanges() async throws {
        let (first, second, third, fourth) = (StubAgent(), StubAgent(), StubAgent(), StubAgent())
        let conversation = "33333333-3333-4333-8333-333333333333"
        first.conversation = conversation
        second.conversation = conversation.uppercased()
        third.conversation = "not a conversation id"
        fourth.conversation = conversation
        let h = try await stubHarness([first, second, third, fourth])
        defer { h.cleanup() }
        let events = await h.subscribe()
        let a = try await h.start()
        let start = ClientMessage.startSession(projectPath: h.project, prompt: nil, permissionMode: .rules, agent: .claude)
        // Held by a live session, whatever the case of the id; and an id that is none.
        #expect(await h.engine.handle(start) == [.error("could not start session")])
        #expect(await h.engine.handle(start) == [.error("could not start session")])
        #expect(second.calls.stops == 1)
        #expect(third.calls.stops == 1)
        // With a prompt: the agent is stopped before it is handed anything.
        let prompted = ClientMessage.startSession(projectPath: h.project, prompt: "do the thing", permissionMode: .rules, agent: .claude)
        #expect(await h.engine.handle(prompted) == [.error("could not start session")])
        #expect(fourth.calls.sends.isEmpty)
        #expect(fourth.calls.stops == 1)
        #expect(await h.sessions().map(\.id) == [a])
        #expect(await h.engine.liveSessionIds == [a])
        #expect(first.calls.stops == 0)
        // No refused session was ever shown as anything but starting, then gone.
        #expect(events.events.compactMap(\.updatedSession).filter { $0.id != a }.allSatisfy { $0.status == .working })
        // A conversation a stored session holds is refused too, and so is one the store cannot vouch for.
        try h.store.setConversation(conversation, sessionId: a)
        #expect(await h.engine.bindConversation(conversation, to: "other") == false)
        #expect(await h.engine.bindConversation(conversation, to: a))
        try h.store.rawDatabase.execute("ALTER TABLE sessions RENAME COLUMN conversation_id TO gone")
        #expect(await h.engine.bindConversation(conversation, to: a) == false)
        events.cancel()
    }

    @Test func aLiveAgentThatLaterReportsAnothersConversationIsStopped() async throws {
        let (first, second, third) = (StubAgent(), StubAgent(), StubAgent())
        let lines = DriveLog()
        let h = try await stubHarness([first, second, third], log: lines.sink)
        defer { h.cleanup() }
        let a = try await h.start()
        let b = try await h.start()
        second.emit(readyEvent(a))
        #expect(await eventually { await h.status(b) == .errored })
        #expect(second.calls.stops == 1)
        #expect(await h.engine.liveSessionIds == [a])
        #expect(await h.timelineItems(b).map(\.kind) == [.notice(text: HostEngine.conversationTakenNotice)])
        #expect(lines.contains("reported a conversation it may not hold"))
        // A resume waits until the stopped agent's last event was handled, then starts another.
        #expect(await h.engine.handle(.resumeSession(sessionId: b)) == [])
        #expect(await eventually { await h.status(b) == .idle })
        #expect(await h.engine.liveSessionIds == [a, b])
    }

    @Test func aDriverThatNeverSaysReadyOrCannotBeRegisteredIsStopped() async throws {
        let (silent, late) = (StubAgent(), StubAgent())
        silent.endsWithoutReady = true
        late.holdsStart = true
        let h = try await stubHarness([silent, late])
        defer { h.cleanup() }
        let session = try h.addSession(status: .idle)
        await #expect(throws: AgentFailure.handshakeFailed(HostEngine.noReadyStep)) { try await h.engine.ensureRunning(session) }
        #expect(silent.calls.stops == 1)
        // The registry got an agent for the session behind the launch's back: the launch
        // stops its own and fails, and its pump handles nothing.
        let launch = Task { try await h.engine.ensureRunning(session) }
        #expect(await eventually { late.startEntered })
        let winner = ProcessIdentity(pid: 4_242, pgid: 4_242, startedAt: Date(timeIntervalSince1970: 1_790_000_000))
        try await h.engine.plant(StubAgent(), transport: NamedProcess(process: winner), for: session.id)
        late.greeting = [.turnStarted(id: "never-handled")]
        late.release()
        await #expect(throws: AgentFailure.refused(HostEngine.alreadyRunningCode)) { try await launch.value }
        #expect(late.calls.stops == 1)
        // The agent that runs keeps its process on record: the refused launch forgets nothing.
        #expect(try h.store.recordedProcesses().map(\.identity) == [winner])
        #expect(await h.status(session.id) == .idle)
        // The same when the conversation got a holder meanwhile.
        let taken = StubAgent()
        taken.holdsStart = true
        taken.conversation = "88888888-8888-4888-8888-888888888888"
        let more = try await stubHarness([taken])
        defer { more.cleanup() }
        let second = try more.addSession(status: .idle)
        let other = try more.addSession(id: "other", status: .idle)
        let racing = Task { try await more.engine.ensureRunning(second) }
        #expect(await eventually { taken.startEntered })
        try await more.engine.plant(StubAgent(), conversation: "88888888-8888-4888-8888-888888888888", for: other.id)
        taken.release()
        await #expect(throws: AgentFailure.refused(HostEngine.conversationInUseCode)) { try await racing.value }
    }

    @Test func codexsUntrustedFolderRestrictsTheSessionUntilItsNextHandshake() async throws {
        let (stub, again) = (StubAgent(), StubAgent())
        let thread = "44444444-4444-4444-8444-444444444444"
        stub.conversation = thread
        stub.greeting = [.notice(.warning(CodexSession.untrustedFolderWarning)), .notice(.warning("something else")), .notice(.compacting)]
        let h = try await stubHarness([stub, again])
        defer { h.cleanup() }
        let events = await h.subscribe()
        let id = try await h.start(agent: .codex)
        #expect(await eventually { await h.engine.flaggedSession(id)?.restriction == .untrustedFolder })
        #expect(await events.waitFor { $0.contains { $0.updatedSession?.restriction == .untrustedFolder } })
        #expect(await h.timelineItems(id).isEmpty)
        stub.emit(.turnStarted(id: "t1"))
        stub.emit(.exited(crashExit))
        #expect(await eventually { await h.status(id) == .errored })
        #expect(await h.engine.handle(.resumeSession(sessionId: id)) == [])
        #expect(await eventually { await h.engine.flaggedSession(id)?.restriction == nil })
        events.cancel()
    }

    @Test func aSignInThatEndedFlagsEverySessionOfTheAgentUntilOneWorksAgain() async throws {
        let (first, second) = (StubAgent(), StubAgent())
        let h = try await stubHarness([first, second])
        defer { h.cleanup() }
        let events = await h.subscribe()
        let a = try await h.start()
        let b = try await h.start()
        first.emit(.notice(.authRequired))
        #expect(await eventually {
            events.messages.contains(.sessionLifecycle(SessionLifecycleState(sessionId: b, needsLogin: true, model: nil, effort: nil, restartAvailable: false, busy: false)))
        })
        let failed = [TimelineItem.Kind.notice(text: "The turn failed: the agent is not signed in.")]
        first.emit(.turnStarted(id: "t1"))
        first.emit(.turnEnded(TurnEnd(outcome: .failed(.auth, "login"), startedByAgent: false)))
        // Two agents' reports reach the engine in no set order, and the later one decides
        // (FLK10). The failure is handled (its notice is stored after the flag) before the
        // other session's turn completes.
        #expect(await eventually { await h.timelineItems(a).map(\.kind) == failed })
        second.emit(.turnStarted(id: "t1"))
        second.emit(.turnEnded(TurnEnd(outcome: .completed, startedByAgent: false)))
        #expect(await eventually { lastLifecycle(of: a, in: events)?.needsLogin == false })
        #expect(lastLifecycle(of: a, in: events)
            == SessionLifecycleState(sessionId: a, needsLogin: false, model: nil, effort: nil, restartAvailable: false, busy: false))
        // A sign-in failure reported after the success flags the agent again.
        second.emit(.turnStarted(id: "t2"))
        second.emit(.turnEnded(TurnEnd(outcome: .failed(.auth, "login"), startedByAgent: false)))
        #expect(await eventually { lastLifecycle(of: a, in: events)?.needsLogin == true })
        #expect(await h.timelineItems(a).map(\.kind) == failed)
        events.cancel()
    }

    /// The last lifecycle state clients heard for `sessionId`.
    private func lastLifecycle(of sessionId: String, in events: StreamRecorder) -> SessionLifecycleState? {
        for message in events.messages.reversed() {
            if case .sessionLifecycle(let state) = message, state.sessionId == sessionId { return state }
        }
        return nil
    }
}
