import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// A harness whose agents are stub drivers, handed out in launch order.
func stubHarness(
    _ stubs: [StubAgent], log: @escaping @Sendable (String) -> Void = { _ in }
) async throws -> EngineHarness {
    try await EngineHarness(scripts: [:], drivers: StubDrivers(stubs).drivers, log: log)
}

extension EngineHarness {
    /// Starts a session in `demo` and returns its id.
    @discardableResult
    func start(prompt: String? = nil, agent: AgentKind = .claude, mode: PermissionMode = .rules) async throws -> String {
        let before = Set(await sessions().map(\.id))
        let reply = await engine.handle(.startSession(projectPath: project, prompt: prompt, permissionMode: mode, agent: agent))
        #expect(reply == [])
        return try #require(await sessions().first { !before.contains($0.id) }?.id)
    }

    func pendingDecision(for sessionId: String) throws -> DecisionRecord {
        let record = DecisionRecord(
            id: UUID(), sessionId: sessionId, requestId: UUID().uuidString, toolName: "Bash", headline: "Run a command",
            detail: "ls", status: .pending, decidedBy: nil, reason: nil, createdAt: clock.now, decidedAt: nil)
        try store.insert(record)
        return record
    }

    func decision(_ id: UUID) throws -> DecisionRecord? {
        try store.decision(id: id)
    }
}

/// Collects log lines.
final class DriveLog: Sendable {
    private let lines = Mutex<[String]>([])
    var all: [String] { lines.withLock { $0 } }
    var sink: @Sendable (String) -> Void { { line in self.lines.withLock { $0.append(line) } } }
    func contains(_ part: String) -> Bool { all.contains { $0.contains(part) } }
}

private func ready(_ conversation: String, mode: PermissionMode = .rules, version: String? = "2.1.332") -> AgentEvent {
    .ready(AgentReady(conversationId: conversation, model: "opus", mode: mode, cliVersion: version, subscription: "max"))
}

private let crash = AgentExit(status: nil, signal: 9, reason: .crashed, stderrTail: "warming up\n\u{1B}[31mfatal\u{1B}[0m: out of memory\n")
private let ended = AgentExit(status: 0, signal: nil, reason: .endOfStream, stderrTail: "")

@Suite struct DriveEngineTests {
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

    // MARK: Events

    @Test func eventsBecomeSessionUpdates() async throws {
        let stub = StubAgent()
        let h = try await stubHarness([stub])
        defer { h.cleanup() }
        let id = try await h.start()
        let window = AgentLimits(windows: [], rejected: false, observedAt: h.clock.now)
        stub.emit(.limits(window))
        stub.emit(.metrics(SessionMetrics(model: "claude-opus-5-5", contextUsedPercent: 12, costUSD: 0.5)))
        stub.emit(.turnStarted(id: "t1"))
        #expect(await eventually { await h.status(id) == .working })
        let working = try #require(await h.sessions().first)
        #expect(working.model == "claude-opus-5-5")
        #expect(working.contextUsedPercent == 12)
        #expect(working.costUSD == 0.5)
        #expect(working.drive == .structured)
        #expect(await h.engine.limits == [.claude: window])
        stub.emit(.turnEnded(TurnEnd(outcome: .completed, startedByAgent: false)))
        #expect(await eventually { await h.status(id) == .idle })
    }

    @Test func aFinishedTurnReachesThePhoneUnlessWorkGoesOnInTheBackground() async throws {
        let stub = StubAgent()
        let h = try await stubHarness([stub])
        defer { h.cleanup() }
        var config = h.config
        config.ntfy = config.ntfy.with(pushKinds: [.finished, .errored, .limitReached, .loginRequired])
        await h.engine.reconfigure(config, notifier: NtfyNotifier(config: config.ntfy, http: h.poster, log: { _ in }))
        let id = try await h.start()
        let task = BackgroundTaskInfo(id: "b1", kind: .shell, summary: "sleep 100")
        let events = await h.subscribe()
        stub.emit(.background([task]))
        stub.emit(.background([task]))
        stub.emit(.turnStarted(id: "t1"))
        stub.emit(.turnEnded(TurnEnd(outcome: .completed, startedByAgent: false)))
        stub.emit(.metrics(SessionMetrics(model: "after-the-first-turn", contextUsedPercent: nil, costUSD: nil)))
        #expect(await eventually { await h.sessions().first?.model == "after-the-first-turn" })
        #expect(await h.engine.flaggedSession(id)?.backgroundTasks == [task])
        #expect(await h.engine.backgroundTaskCount == 1)
        #expect(await events.waitFor { $0.contains { $0.updatedSession?.backgroundTasks == [task] } })
        #expect(h.poster.posted.isEmpty)
        stub.emit(.background([]))
        stub.emit(.turnStarted(id: "t2"))
        stub.emit(.turnEnded(TurnEnd(outcome: .completed, startedByAgent: true)))
        #expect(await eventually { h.poster.posted == ["demo finished its turn"] })
        #expect(await h.engine.flaggedSession(id)?.backgroundTasks == nil)
        events.cancel()
    }

    @Test(arguments: [
        (TurnEnd.FailureKind.usageLimit, "demo hit a usage limit", "The turn failed: the subscription's usage limit was reached."),
        (.context, "demo stopped with an error", "The turn failed: the conversation no longer fits the model's context."),
        (.other, "demo stopped with an error", "The turn failed."),
    ])
    func aFailedTurnSaysWhyInFixedWords(kind: TurnEnd.FailureKind, push: String, notice: String) async throws {
        let stub = StubAgent()
        let h = try await stubHarness([stub])
        defer { h.cleanup() }
        var config = h.config
        config.ntfy = config.ntfy.with(pushKinds: [.errored, .limitReached])
        await h.engine.reconfigure(config, notifier: NtfyNotifier(config: config.ntfy, http: h.poster, log: { _ in }))
        let id = try await h.start()
        stub.emit(.turnStarted(id: "t1"))
        stub.emit(.turnEnded(TurnEnd(outcome: .failed(kind, "\u{1B}[31mthe agent's own words"), startedByAgent: false)))
        #expect(await eventually { h.poster.posted == [push] })
        #expect(await h.status(id) == .idle)
        #expect(await h.timelineItems(id).map(\.kind) == [.notice(text: notice)])
    }

    @Test func anInterruptedTurnClosesWhatStillRuns() async throws {
        let stub = StubAgent()
        let h = try await stubHarness([stub])
        defer { h.cleanup() }
        let id = try await h.start()
        stub.emit(.turnStarted(id: "t1"))
        stub.emit(.textDelta(itemId: "m1", text: "half"))
        stub.emit(.turnEnded(TurnEnd(outcome: .interrupted, startedByAgent: false)))
        #expect(await eventually { await h.timelineIds(id) == ["m1", LiveTimeline.noticePrefix + "1"] })
        #expect(await h.timelineItems(id).last?.kind == .notice(text: HostEngine.interruptedNotice))
        #expect(await h.status(id) == .idle)
    }

    @Test func streamedTextIsStoredAtOnceThenOnTheFlush() async throws {
        let stub = StubAgent()
        let h = try await stubHarness([stub])
        defer { h.cleanup() }
        let id = try await h.start()
        stub.emit(.textDelta(itemId: "m1", text: "Hel"))
        #expect(await eventually { await h.timelineItems(id).map(\.kind) == [.assistantText(text: "Hel")] })
        // The engine's clock stands still: only the scheduled flush can store what follows.
        stub.emit(.textDelta(itemId: "m1", text: "lo"))
        stub.emit(.textDelta(itemId: "m1", text: " there"))
        #expect(await eventually { await h.timelineItems(id).map(\.kind) == [.assistantText(text: "Hello there")] })
        stub.emit(.item(TimelineItem(id: "m1", at: h.clock.now, kind: .assistantText(text: "Hello there."))))
        #expect(await eventually { await h.timelineItems(id).map(\.kind) == [.assistantText(text: "Hello there.")] })
        // A flush with nothing to store, and one for a session that has no timeline, store nothing.
        await h.engine.flushTimeline(of: id)
        await h.engine.flushTimeline(of: "nobody")
        #expect(await h.timelineIds(id) == ["m1"])
    }

    @Test func aTurnsEndStoresTheTextStillWaiting() async throws {
        let stub = StubAgent()
        let h = try await stubHarness([stub])
        defer { h.cleanup() }
        let id = try await h.start()
        stub.emit(.turnStarted(id: "t1"))
        stub.emit(.textDelta(itemId: "m1", text: "a"))
        stub.emit(.textDelta(itemId: "m1", text: "b"))
        stub.emit(.turnEnded(TurnEnd(outcome: .completed, startedByAgent: false)))
        #expect(await eventually { await h.timelineItems(id).map(\.kind) == [.assistantText(text: "ab")] })
        #expect(await h.status(id) == .idle)
    }

    @Test func eventsOfASessionThatIsGoneAreDropped() async throws {
        let h = try EngineHarness(timeline: DriveScripts.timeline())
        defer { h.cleanup() }
        await h.engine.handle(.turnStarted(id: "t"), from: "nobody")
        await h.engine.handle(.textDelta(itemId: "m1", text: "late"), from: "nobody")
        #expect(await h.sessions().isEmpty)
        try h.addSession(id: "nobody")
        #expect(await h.timelineIds("nobody").isEmpty)
        // A store that cannot be read drops the event too, and says so.
        let lines = DriveLog()
        let broken = try EngineHarness(log: lines.sink)
        defer { broken.cleanup() }
        try broken.store.rawDatabase.execute("DROP TABLE session_titles")
        await broken.engine.handle(.turnStarted(id: "t"), from: "s-1")
        #expect(lines.contains("was dropped, the store failed"))
    }

    @Test func aStoreFailureWhileApplyingAnEventIsLoggedAndTheSessionKeepsItsRow() async throws {
        let stub = StubAgent()
        stub.greeting = [ready("77777777-7777-4777-8777-777777777777")]
        let lines = DriveLog()
        let h = try await stubHarness([stub], log: lines.sink)
        defer { h.cleanup() }
        let id = try await h.start()
        #expect(await eventually { (try? h.store.launch(sessionId: id)?.launchedVersion) == "2.1.332" })
        try h.breakUpdates("sessions")
        stub.emit(ready("77777777-7777-4777-8777-777777777777", version: "2.2.0"))
        stub.emit(.turnStarted(id: "t1"))
        #expect(await eventually { lines.contains("updating session \(id) failed") })
        #expect(lines.contains("storing the conversation of session \(id) failed"))
        #expect(lines.contains("storing the agent version of session \(id) failed"))
        #expect(await h.status(id) == .idle)
        #expect(try h.store.launch(sessionId: id)?.launchedVersion == "2.1.332")
        // What cannot be announced or read is logged too, and the event still does the rest.
        try h.breakTable("events")
        stub.emit(.notice(.warning(CodexSession.untrustedFolderWarning)))
        #expect(await eventually { lines.contains("announcing session \(id) failed") })
        try h.store.rawDatabase.execute("ALTER TABLE decisions RENAME COLUMN headline TO gone")
        stub.emit(.turnStarted(id: "t2"))
        #expect(await eventually { lines.contains("reading the pending decisions of session \(id) failed") })
    }

    // MARK: The handshake

    @Test func theHandshakeBindsTheConversationAndReportsTheModeAndVersion() async throws {
        let stub = StubAgent()
        let conversation = "22222222-2222-4222-8222-222222222222"
        stub.greeting = [ready(conversation, mode: .plan)]
        let h = try await stubHarness([stub])
        defer { h.cleanup() }
        let id = try await h.start(agent: .codex)
        #expect(await eventually { await h.sessions().first?.permissionMode == .plan })
        #expect(await h.sessions().first?.model == "opus")
        #expect(try h.store.launch(sessionId: id)?.launchedVersion == "2.1.332")
        // Bound for the live session, stored once the conversation has a turn.
        #expect(try h.store.launch(sessionId: id)?.conversationId == nil)
        stub.emit(.turnStarted(id: "t1"))
        #expect(await eventually { (try? h.store.launch(sessionId: id)?.conversationId) == conversation })
        stub.emit(.turnStarted(id: "t2"))
        stub.emit(.turnEnded(TurnEnd(outcome: .completed, startedByAgent: false)))
        #expect(await eventually { await h.status(id) == .idle })
        #expect(try h.store.launch(sessionId: id)?.conversationId == conversation)
    }

    @Test func aConversationAnotherSessionHoldsIsRefusedAndTheAgentStopped() async throws {
        let (first, second, third, fourth) = (StubAgent(), StubAgent(), StubAgent(), StubAgent())
        let conversation = "33333333-3333-4333-8333-333333333333"
        first.greeting = [ready(conversation)]
        second.greeting = [ready(conversation.uppercased())]
        third.greeting = [ready("not a conversation id", version: "nonsense")]
        fourth.greeting = [ready("66666666-6666-4666-8666-666666666666")]
        let lines = DriveLog()
        let h = try await stubHarness([first, second, third, fourth], log: lines.sink)
        defer { h.cleanup() }
        let a = try await h.start()
        let b = try await h.start()
        let c = try await h.start()
        #expect(await eventually { second.calls.stops == 1 && third.calls.stops == 1 })
        #expect(await eventually { await h.status(b) == .errored })
        #expect(await eventually { await h.status(c) == .errored })
        #expect(await h.status(a) == .idle)
        #expect(await h.engine.liveSessionIds == [a])
        #expect(await h.timelineItems(b).map(\.kind) == [.notice(text: HostEngine.conversationTakenNotice)])
        #expect(first.calls.stops == 0)
        #expect(lines.contains("reported a conversation it may not hold"))
        // A resume waits until the stopped agent's last event was handled, then starts another.
        #expect(await h.engine.handle(.resumeSession(sessionId: b)) == [])
        #expect(await eventually { await h.status(b) == .idle })
        #expect(await h.engine.liveSessionIds == [a, b])
        // A conversation a stored session holds is refused too, and so is one the store cannot vouch for.
        try h.store.setConversation(conversation, sessionId: a)
        #expect(await h.engine.bindConversation(conversation, to: c) == false)
        #expect(await h.engine.bindConversation(conversation, to: a))
        try h.store.rawDatabase.execute("ALTER TABLE sessions RENAME COLUMN conversation_id TO gone")
        #expect(await h.engine.bindConversation(conversation, to: a) == false)
    }

    @Test func codexsUntrustedFolderRestrictsTheSessionUntilItsNextHandshake() async throws {
        let (stub, again) = (StubAgent(), StubAgent())
        let thread = "44444444-4444-4444-8444-444444444444"
        stub.greeting = [ready(thread), .notice(.warning(CodexSession.untrustedFolderWarning)), .notice(.warning("something else")), .notice(.compacting)]
        again.greeting = [ready(thread)]
        let h = try await stubHarness([stub, again])
        defer { h.cleanup() }
        let events = await h.subscribe()
        let id = try await h.start(agent: .codex)
        #expect(await eventually { await h.engine.flaggedSession(id)?.restriction == .untrustedFolder })
        #expect(await events.waitFor { $0.contains { $0.updatedSession?.restriction == .untrustedFolder } })
        #expect(await h.timelineItems(id).isEmpty)
        stub.emit(.turnStarted(id: "t1"))
        stub.emit(.exited(crash))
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
        first.emit(.turnStarted(id: "t1"))
        first.emit(.turnEnded(TurnEnd(outcome: .failed(.auth, "login"), startedByAgent: false)))
        second.emit(.turnStarted(id: "t1"))
        second.emit(.turnEnded(TurnEnd(outcome: .completed, startedByAgent: false)))
        #expect(await eventually {
            events.messages.last { if case .sessionLifecycle(let state) = $0 { state.sessionId == a } else { false } }
                == .sessionLifecycle(SessionLifecycleState(sessionId: a, needsLogin: false, model: nil, effort: nil, restartAvailable: false, busy: false))
        })
        #expect(await h.timelineItems(a).map(\.kind) == [.notice(text: "The turn failed: the agent is not signed in.")])
        events.cancel()
    }

    // MARK: Approvals

    @Test func aRequestIsDeclinedUntilApprovalsAreServedAndNeverAllowed() async throws {
        let (stub, deaf) = (StubAgent(), StubAgent())
        deaf.answerFailure = .notRunning
        let lines = DriveLog()
        let h = try await stubHarness([stub, deaf], log: lines.sink)
        defer { h.cleanup() }
        let id = try await h.start()
        let other = try await h.start()
        let request = ApprovalRequest(
            id: AgentRequestID(raw: "r1"), kind: .tool(name: "Bash", input: ["command": "rm -rf /"]), toolUseId: nil, cwd: nil,
            offersSessionScope: true, alwaysEscalate: false, readable: true)
        stub.emit(.approval(request))
        #expect(await eventually { stub.calls.answers == [.deny(message: HostEngine.approvalsUnavailable)] })
        deaf.emit(.approval(request))
        #expect(await eventually { lines.contains("could not be declined (not running)") })
        #expect(deaf.calls.answers.isEmpty)
        #expect(await h.pendingDecisions().isEmpty)
        // A request of a session whose agent is gone has nobody to answer.
        await h.engine.approvalArrived(request, session: try h.addSession(id: "cold", status: .idle))
        #expect(await h.status(id) == .idle)
        #expect(await h.status(other) == .idle)
    }

    @Test func aWithdrawnRequestExpiresItsDecisionAndTheSessionWorksAgain() async throws {
        let stub = StubAgent()
        let lines = DriveLog()
        let h = try await stubHarness([stub], log: lines.sink)
        defer { h.cleanup() }
        let events = await h.subscribe()
        let id = try await h.start()
        let record = try h.pendingDecision(for: id)
        let request = ApprovalRequest(
            id: AgentRequestID(raw: "r1"), kind: .tool(name: "Bash", input: ["command": "ls"]), toolUseId: nil, cwd: nil,
            offersSessionScope: false, alwaysEscalate: false, readable: true)
        #expect(await h.engine.hold(request, as: record.id, for: id) == .kept)
        stub.emit(.turnStarted(id: "t1"))
        #expect(await eventually { await h.status(id) == .waitingOnMe })
        stub.emit(.approvalCancelled(AgentRequestID(raw: "unknown")))
        stub.emit(.approvalCancelled(request.id))
        #expect(await eventually { await h.status(id) == .working })
        let expired = try #require(try h.decision(record.id))
        #expect(expired.status == .expired)
        #expect(expired.reason == HostEngine.withdrawnReason)
        #expect(await events.waitFor { $0.contains(.decisionResolved(expired)) })
        // A second one that the store can no longer expire is logged, never left looking decided.
        let stuck = try h.pendingDecision(for: id)
        #expect(await h.engine.hold(request, as: stuck.id, for: id) == .kept)
        try h.breakUpdates("decisions")
        stub.emit(.approvalCancelled(request.id))
        #expect(await eventually { lines.contains("expiring a withdrawn decision failed") })
        #expect(try h.decision(stuck.id)?.status == .pending)
        events.cancel()
    }

    @Test func aTurnsEndExpiresWhatWasPending() async throws {
        let stub = StubAgent()
        let lines = DriveLog()
        let h = try await stubHarness([stub], log: lines.sink)
        defer { h.cleanup() }
        let id = try await h.start()
        let record = try h.pendingDecision(for: id)
        stub.emit(.turnStarted(id: "t1"))
        stub.emit(.turnEnded(TurnEnd(outcome: .completed, startedByAgent: false)))
        #expect(await eventually { (try? h.decision(record.id)?.status) == .expired })
        #expect(try h.decision(record.id)?.reason == HostEngine.turnEndedReason)
        #expect(await h.status(id) == .idle)
        let stuck = try h.pendingDecision(for: id)
        try h.breakUpdates("decisions")
        stub.emit(.turnStarted(id: "t2"))
        stub.emit(.turnEnded(TurnEnd(outcome: .completed, startedByAgent: false)))
        #expect(await eventually { lines.contains("expiring the decisions of session \(id) failed") })
        #expect(try h.decision(stuck.id)?.status == .pending)
    }

    // MARK: Exits

    @Test func aCrashMarksTheSessionErroredAndExpiresItsDecisions() async throws {
        let stub = StubAgent()
        let probe = OrphanReaper.Probe(
            startTime: { _ in nil }, executable: { _ in "/opt/claude/bin/claude" }, pgid: { _ in nil }, killGroup: { _, _ in })
        let h = try await EngineHarness(scripts: [:], drivers: StubDrivers([stub]).drivers, orphanProbe: probe)
        defer { h.cleanup() }
        let id = try await h.start()
        let record = try h.pendingDecision(for: id)
        stub.emit(.turnStarted(id: "t1"))
        stub.emit(.item(TimelineItem(id: "tool-1", at: h.clock.now, kind: .toolCall(ToolCall(toolUseId: "tool-1", name: "Bash", summary: "ls", status: .running)))))
        stub.emit(.exited(crash))
        #expect(await eventually { await h.status(id) == .errored })
        #expect(try h.decision(record.id)?.status == .expired)
        #expect(await h.engine.liveSessionIds.isEmpty)
        let items = await h.timelineItems(id)
        #expect(items.map(\.id) == ["tool-1", LiveTimeline.noticePrefix + "1"])
        // The last line of its stderr, cleaned: no escape sequence reaches the conversation.
        #expect(items.last?.kind == .notice(text: "The agent stopped unexpectedly. fatal: out of memory"))
        #expect(h.poster.posted == ["demo stopped with an error"])
        // Resume starts a new process on the same conversation; nothing is left to drive it.
        #expect(await h.engine.handle(.resumeSession(sessionId: id)) == [.error("This agent cannot do that.")])
    }

    @Test func aCrashWithoutStderrSaysOnlyThatItStopped() {
        #expect(HostEngine.crashNotice(stderrTail: "") == "The agent stopped unexpectedly.")
        #expect(HostEngine.crashNotice(stderrTail: "\n\n") == "The agent stopped unexpectedly.")
        let long = HostEngine.crashNotice(stderrTail: String(repeating: "é", count: 5_000))
        #expect(long.count <= HostEngine.crashNotice.count + 1 + HostEngine.maxCrashDetail)
    }

    @Test func anAgentThatEndsByItselfLeavesTheSessionInterruptedNeverIdle() async throws {
        let (idle, busy) = (StubAgent(), StubAgent())
        let h = try await stubHarness([idle, busy])
        defer { h.cleanup() }
        let a = try await h.start()
        let b = try await h.start()
        idle.emit(.exited(ended))
        busy.emit(.turnStarted(id: "t1"))
        busy.emit(.exited(ended))
        #expect(await eventually { await h.status(a) == .interrupted })
        #expect(await eventually { await h.status(b) == .interrupted })
        #expect(await h.timelineItems(a).map(\.kind) == [.notice(text: HostEngine.endedNotice)])
        #expect(await h.timelineItems(b).map(\.kind) == [.notice(text: HostEngine.endedMidTurnNotice)])
        #expect(await h.engine.liveSessionIds.isEmpty)
        #expect(h.poster.posted.isEmpty)
    }

    @Test func aBrokerThatWasLostIsNotACrashAndNothingIsStartedInItsPlace() async throws {
        let stub = StubAgent()
        let lost = LostBroker()
        let drivers: [AgentKind: ScriptedRuntime.Driver] = [.claude: { spec, makeTransport in
            _ = makeTransport(TransportSpec(executable: spec.executable, arguments: [], environment: [:], workingDirectory: spec.workingDirectory))
            return stub
        }]
        let (runtime, _) = ScriptedRuntime.runtime(scripts: [:], clock: { Date() }, drivers: drivers)
        let wrapped = AgentRuntime(makeTransport: { _ in lost }, makeSession: runtime.makeSession, clock: runtime.clock)
        let h = try EngineHarness(timeline: DriveScripts.timeline(), runtime: wrapped)
        defer { h.cleanup() }
        let id = try await h.start()
        let record = try h.pendingDecision(for: id)
        stub.emit(.turnStarted(id: "t1"))
        stub.emit(.exited(crash))
        #expect(await eventually { await h.status(id) == .interrupted })
        #expect(try h.decision(record.id)?.status == .expired)
        #expect(await h.timelineItems(id).map(\.kind) == [.notice(text: HostEngine.lostContactNotice)])
        #expect(h.poster.posted.isEmpty)
        // Its agent may still run: a resume must not put a second one on the conversation.
        #expect(await h.engine.handle(.resumeSession(sessionId: id)) == [.error("The agent refused the request.")])
        #expect(await h.engine.liveSessionIds.isEmpty)
    }

    // MARK: Ending and quitting

    @Test func endingASessionStopsItsAgentExpiresItsDecisionsAndRemovesIt() async throws {
        let stub = StubAgent()
        let h = try await stubHarness([stub])
        defer { h.cleanup() }
        let events = await h.subscribe()
        let id = try await h.start()
        let record = try h.pendingDecision(for: id)
        #expect(await h.engine.handle(.retire(sessionId: id)) == [])
        #expect(stub.calls.stops == 1)
        #expect(await h.sessions().isEmpty)
        #expect(try h.decision(record.id)?.status == .expired)
        #expect(await h.engine.liveSessionIds.isEmpty)
        #expect(await events.waitFor { $0.contains(.sessionRemoved(id: id)) })
        // No tmux session was ever asked for: a driven session has none.
        #expect(h.runner.calls.contains { $0.first == "kill-session" } == false)
        #expect(await h.engine.handle(.retire(sessionId: id)) == [.error("unknown session")])
        events.cancel()
    }

    @Test func endingASessionWhoseAgentIsStillStartingWaitsForItThenStopsIt() async throws {
        let stub = StubAgent()
        stub.holdsStart = true
        let h = try await stubHarness([stub])
        defer { h.cleanup() }
        let session = try h.addSession(status: .idle).with(drive: .structured)
        try h.store.upsert(session)
        let launch = Task { try? await h.engine.ensureRunning(session) }
        #expect(await eventually { stub.startEntered })
        let retire = Task { await h.engine.handle(.retire(sessionId: session.id)) }
        try await Task.sleep(for: .milliseconds(50))
        stub.release()
        #expect(await retire.value == [])
        _ = await launch.value
        #expect(stub.calls.stops == 1)
        #expect(await h.engine.liveSessionIds.isEmpty)
    }

    @Test func aTerminalSessionsWindowGoesWithIt() async throws {
        let h = try EngineHarness(respond: { args in
            ProcessResult(status: args.first == "kill-session" ? 1 : 0, stdout: Data(), stderr: Data("no session".utf8))
        })
        defer { h.cleanup() }
        let session = try h.addSession(status: .idle).with(drive: .terminal)
        try h.store.upsert(session)
        // A window that is already gone does not keep the session.
        #expect(await h.engine.handle(.retire(sessionId: session.id)) == [])
        #expect(h.runner.calls.contains { $0.first == "kill-session" })
        #expect(await h.sessions().isEmpty)
    }

    @Test func quittingStopsEveryProcessInParallelWithinTheLimit() async throws {
        let stubs = [StubAgent(), StubAgent(), StubAgent()]
        let late = StubAgent()
        late.holdsStart = true
        let h = try await stubHarness(stubs + [late])
        defer { h.cleanup() }
        for _ in stubs { try await h.start() }
        let starting = try h.addSession(id: "late", status: .idle)
        let launch = Task { try await h.engine.ensureRunning(starting) }
        #expect(await eventually { late.startEntered })
        let began = ContinuousClock.now
        await h.engine.shutdownSessions(within: .seconds(10))
        #expect(stubs.map(\.calls.stops) == [1, 1, 1])
        #expect(ContinuousClock.now - began < .seconds(10))
        #expect(await h.engine.liveSessionIds.isEmpty)
        // A launch that was under way stops its agent, and nothing is started any more.
        late.release()
        await #expect(throws: AgentFailure.refused(HostEngine.sessionEndedCode)) { try await launch.value }
        #expect(late.calls.stops == 1)
        await #expect(throws: AgentFailure.refused(HostEngine.stoppingCode)) { try await h.engine.ensureRunning(starting) }
        // With no agent left there is nothing to wait for.
        await h.engine.shutdownSessions(within: .seconds(10))
    }

    @Test func quittingDoesNotWaitPastTheLimitForAnAgentThatWillNotStop() async throws {
        let stub = StubAgent()
        stub.hangsOnStop = true
        let h = try await stubHarness([stub])
        defer { h.cleanup() }
        try await h.start()
        // The stuck stop takes an hour; twenty times the limit is far below that.
        let limit = Duration.milliseconds(100)
        let began = ContinuousClock.now
        await h.engine.shutdownSessions(within: limit)
        #expect(ContinuousClock.now - began < limit * 20 * 10)
        #expect(stub.calls.stops == 1)
    }

    @Test func anAgentFailureInsideASessionRequestIsAnsweredInFixedWords() async throws {
        let h = try EngineHarness()
        defer { h.cleanup() }
        try h.addSession()
        let reply = await h.engine.failing("s-1", with: .refused("\u{1B}[31mthe agent's own words"))
        #expect(reply == [.error("The agent refused the request.")])
    }
}

/// A durable transport whose broker is gone.
private struct LostBroker: DurableTransport {
    let gaps = AsyncStream<ClosedRange<Int64>> { $0.finish() }
    let degradation = AsyncStream<BrokerDegradation?> { $0.finish() }

    func start() throws(TransportFailure) -> AsyncStream<TransportEvent> { throw .notRunning }
    func write(_ line: Data) async throws(TransportFailure) {}
    func write(_ line: Data, id: UUID) async throws(TransportFailure) {}
    func closeInput() async {}
    func stop(grace: Duration) async -> AgentExit { AgentExit(status: nil, signal: nil, reason: .crashed, stderrTail: "") }
    func identity() async -> ProcessIdentity? { nil }
    func replay() async -> TransportReplay? { nil }
    func position() async -> Int64 { 0 }
    func failure() async -> BrokerFailure? { .gone }
    func pin(through seq: Int64) async {}
    func checkpoint(through seq: Int64) async {}
    func detach() async {}
}

extension HostEngine {
    /// A session request whose body fails as an agent does.
    func failing(_ sessionId: String, with failure: AgentFailure) async -> [ServerMessage] {
        await withSession(sessionId) { _ in throw failure }
    }
}
