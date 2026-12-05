import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// How agents end: by themselves, with their session, and when the host quits.
@Suite struct DriveExitTests {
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
        stub.emit(.exited(crashExit))
        #expect(await eventually { await h.status(id) == .errored })
        #expect(try h.decision(record.id)?.status == .expired)
        #expect(await h.engine.liveSessionIds.isEmpty)
        let items = await h.timelineItems(id)
        #expect(items.map(\.id) == ["tool-1", LiveTimeline.noticePrefix + "1"])
        // The last line of its stderr, cleaned: no escape sequence reaches the conversation.
        #expect(items.last?.kind == .notice(text: "The agent stopped unexpectedly. It last wrote: “fatal: out of memory”"))
        #expect(h.poster.posted == [AttentionPush.crashedHeadline(project: "demo")])
        // Resume starts a new process on the same conversation; nothing is left to drive it.
        #expect(await h.engine.handle(.resumeSession(sessionId: id)) == [.error("This agent cannot do that.")])
    }

    @Test func aCrashWithoutStderrSaysOnlyThatItStopped() {
        #expect(HostEngine.crashNotice(stderrTail: "") == "The agent stopped unexpectedly.")
        #expect(HostEngine.crashNotice(stderrTail: "\n\n") == "The agent stopped unexpectedly.")
        let long = HostEngine.crashNotice(stderrTail: String(repeating: "é", count: 5_000))
        #expect(long.count <= HostEngine.crashNotice.count + 1 + HostEngine.crashDetailLead.count + 2 + HostEngine.maxCrashDetail)
    }

    @Test func anAgentThatEndsByItselfLeavesTheSessionInterruptedNeverIdle() async throws {
        let (idle, busy) = (StubAgent(), StubAgent())
        let h = try await stubHarness([idle, busy])
        defer { h.cleanup() }
        let a = try await h.start()
        let b = try await h.start()
        idle.emit(.exited(endedExit))
        busy.emit(.turnStarted(id: "t1"))
        busy.emit(.exited(endedExit))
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
            stub.conversation = DriveScripts.sessionId(1)
            return stub
        }]
        let (runtime, _) = ScriptedRuntime.runtime(scripts: [:], clock: { Date() }, drivers: drivers)
        let wrapped = AgentRuntime(makeTransport: { _ in lost }, makeSession: runtime.makeSession, clock: runtime.clock)
        let h = try EngineHarness(timeline: DriveScripts.timeline(), runtime: wrapped)
        defer { h.cleanup() }
        let id = try await h.start()
        let record = try h.pendingDecision(for: id)
        stub.emit(.turnStarted(id: "t1"))
        stub.emit(.exited(crashExit))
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

    /// One writer: while a stopped agent's last events are still being handled, nothing
    /// starts another one for the session.
    @Test func aLaunchWaitsForTheStoppedAgentsLastEvent() async throws {
        let (old, new) = (StubAgent(), StubAgent())
        old.holdsStop = true
        let drivers = StubDrivers([old, new])
        let h = try await EngineHarness(scripts: [:], drivers: drivers.drivers)
        defer { h.cleanup() }
        let id = try await h.start()
        let session = try #require(await h.sessions().first)
        let stopping = Task { await h.engine.stopAgent(of: id) }
        #expect(await eventually { old.stopEntered })
        let launch = Task { try await h.engine.ensureRunning(session) }
        try await Task.sleep(for: .milliseconds(50))
        // The old agent has not said its last word: no second driver was even made.
        #expect(drivers.launched.count == 1)
        old.emit(.metrics(SessionMetrics(model: "the-old-agents-last-word", contextUsedPercent: nil, costUSD: nil)))
        old.releaseStop()
        await stopping.value
        _ = try await launch.value
        #expect(drivers.launched.count == 2)
        #expect(await h.sessions().first?.model == "opus")
        #expect(await h.engine.liveSessionIds == [id])
        // The old driver's exit came after the new one could have been registered: it
        // removed nothing that was not its own.
        new.emit(.turnStarted(id: "t1"))
        #expect(await eventually { await h.status(id) == .working })
    }

    @Test func anExitRemovesOnlyItsOwnDriver() async throws {
        let stub = StubAgent()
        let h = try await stubHarness([stub])
        defer { h.cleanup() }
        let id = try await h.start()
        // An exit from an earlier launch of the session (its number is not the live driver's).
        await h.engine.handle(.exited(StubAgent.stopped), from: id, generation: 0)
        #expect(await h.engine.liveSessionIds == [id])
        stub.emit(.exited(StubAgent.stopped))
        #expect(await eventually { await h.engine.liveSessionIds.isEmpty })
    }

    @Test func nothingIsStartedForASessionThatIsBeingEnded() async throws {
        let (stub, never) = (StubAgent(), StubAgent())
        stub.holdsStop = true
        let drivers = StubDrivers([stub, never])
        let h = try await EngineHarness(scripts: [:], drivers: drivers.drivers)
        defer { h.cleanup() }
        let id = try await h.start()
        let session = try #require(await h.sessions().first)
        let retire = Task { await h.engine.handle(.retire(sessionId: id)) }
        #expect(await eventually { stub.stopEntered })
        await #expect(throws: AgentFailure.refused(HostEngine.sessionEndedCode)) { try await h.engine.ensureRunning(session) }
        stub.releaseStop()
        #expect(await retire.value == [])
        #expect(drivers.launched.count == 1)
        #expect(await h.sessions().isEmpty)
    }

    /// Spec §6.6: three crashes within a minute stop automatic resuming.
    @Test func threeCrashesWithinAMinuteStopAutomaticResuming() async throws {
        let stubs = (0..<5).map { _ in StubAgent() }
        let h = try await stubHarness(stubs)
        defer { h.cleanup() }
        let id = try await h.start()
        let session = try #require(await h.sessions().first)
        for (round, stub) in stubs.prefix(3).enumerated() {
            if round > 0 { _ = try await h.engine.ensureRunning(session) }
            h.clock.advance(by: 10)
            stub.emit(.exited(crashExit))
            #expect(await eventually { await h.engine.liveSessionIds.isEmpty })
        }
        #expect(await h.status(id) == .errored)
        let notices = await h.timelineItems(id).map(\.kind)
        #expect(notices.count == 3)
        #expect(notices.last == .notice(text: HostEngine.crashLoopNotice))
        #expect(notices.first == .notice(text: "The agent stopped unexpectedly. It last wrote: “fatal: out of memory”"))
        // Nothing starts it by itself any more…
        await #expect(throws: AgentFailure.refused(HostEngine.crashLoopCode)) { try await h.engine.ensureRunning(session) }
        // …but the user's own Resume does, and the count starts again.
        #expect(await h.engine.handle(.resumeSession(sessionId: id)) == [])
        #expect(await h.engine.liveSessionIds == [id])
        stubs[3].emit(.exited(crashExit))
        #expect(await eventually { await h.engine.liveSessionIds.isEmpty })
        _ = try await h.engine.ensureRunning(session)
        // Crashes more than a minute apart are not a loop.
        #expect(await h.engine.isCrashLooping(id) == false)
        h.clock.advance(by: CrashLoop.window)
        await h.engine.noteCrash(of: id)
        #expect(await h.engine.isCrashLooping(id) == false)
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
        await #expect(throws: AgentFailure.refused(HostEngine.stoppingCode)) { try await launch.value }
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
        // The stuck stop takes an hour; two minutes is far below that, and far above a slow runner.
        let limit = Duration.milliseconds(100)
        let began = ContinuousClock.now
        await h.engine.shutdownSessions(within: limit)
        #expect(ContinuousClock.now - began < .seconds(120))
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
