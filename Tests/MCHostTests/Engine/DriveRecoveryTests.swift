import Foundation
import MCProtocol
import Testing
@testable import MCHost

private func stored(_ id: String, _ status: SessionStatus, agent: AgentKind = .claude) -> SessionInfo {
    SessionInfo(
        id: id, name: "demo-" + id, projectPath: "/replaced", status: status, lastActivity: Date(timeIntervalSince1970: 1_800_000_000),
        task: nil, agent: agent, drive: .structured)
}

private func working(_ id: String) -> SessionInfo { stored(id, .working) }
private func idle(_ id: String) -> SessionInfo { stored(id, .idle) }

private let conversation = "55555555-5555-4555-8555-555555555555"

@Suite struct DriveRecoveryTests {
    @Test func relaunchInterruptsWorkingSessionsAndSpawnsNothing() async throws {
        var pending: DecisionRecord?
        let h = try await EngineHarness(
            restoring: [working("a"), idle("b"), stored("c", .waitingOnMe), stored("d", .errored)], cause: .hostCrash
        ) { h in pending = try h.pendingDecision(for: "c") }
        defer { h.cleanup() }
        #expect(await h.status("a") == .interrupted)
        #expect(await h.status("b") == .idle)
        #expect(await h.status("c") == .interrupted)
        #expect(await h.status("d") == .errored)
        #expect(h.recorder.specs.isEmpty)
        #expect(await h.timelineIds("a").last?.hasPrefix(LiveTimeline.noticePrefix) == true)
        #expect(await h.timelineItems("a").last?.kind == .notice(text: HostEngine.restartNotice(.hostCrash)))
        #expect(await h.timelineIds("b").isEmpty)
        // Nothing waits on a decision any more: it expires, and is asked again after a resume.
        let pendingId = try #require(pending).id
        let expired = try #require(try h.decision(pendingId))
        #expect(expired.status == .expired)
        #expect(expired.reason == HostEngine.interruptedReason)
        #expect(await h.engine.interruptedSessionIds() == ["a", "c"])
    }

    @Test func aStoreThatFailsAtStartFailsTheStart() async throws {
        let h = try EngineHarness()
        defer { h.cleanup() }
        try h.addSession(status: .working)
        try h.breakUpdates("sessions")
        await #expect(throws: (any Error).self) { try await h.engine.start() }
        #expect(try h.session()?.status == .working)
    }

    @Test func aDecisionOfASessionThatIsGoneExpiresAtStartToo() async throws {
        let h = try EngineHarness()
        defer { h.cleanup() }
        let orphan = try h.pendingDecision(for: "no-such-session")
        let events = await h.subscribe()
        try await h.engine.start()
        let expired = try #require(try h.decision(orphan.id))
        #expect(expired.status == .expired)
        #expect(await events.waitFor { $0.contains(.decisionResolved(expired)) })
        events.cancel()
    }

    @Test func aStoreThatCannotListSessionsHasNoneToResume() async throws {
        let lines = DriveLog()
        let h = try EngineHarness(log: lines.sink)
        defer { h.cleanup() }
        try h.addSession(status: .interrupted)
        #expect(await h.engine.interruptedSessionIds() == ["s-1"])
        try h.store.rawDatabase.execute("DROP TABLE session_titles")
        #expect(await h.engine.interruptedSessionIds().isEmpty)
        #expect(lines.contains("listing interrupted sessions failed"))
    }

    @Test func aRebootSaysSo() async throws {
        let h = try await EngineHarness(restoring: [working("a")], cause: .reboot)
        defer { h.cleanup() }
        #expect(await h.timelineItems("a").last?.kind == .notice(text: HostEngine.restartNotice(.reboot)))
        #expect(HostEngine.restartNotice(.clean) == HostEngine.restartNotice(.hostCrash))
    }

    @Test func resumingAnInterruptedSessionUsesResume() async throws {
        let stub = StubAgent()
        let past = [TimelineItem(id: "old-1", at: Date(timeIntervalSince1970: 1), kind: .userMessage(text: "before the restart"))]
        stub.past = past
        stub.version = nil
        stub.greeting = [
            .item(TimelineItem(id: "new-1", at: Date(timeIntervalSince1970: 2), kind: .assistantText(text: "after"))),
        ]
        let h = try await EngineHarness(
            restoring: [working("a"), idle("b")], cause: .hostCrash, drivers: StubDrivers([stub]).drivers
        ) { h in try h.store.setConversation(conversation, sessionId: "a") }
        defer { h.cleanup() }
        #expect(await h.engine.handle(.resumeSession(sessionId: "a")) == [])
        #expect(h.recorder.specs.map(\.conversation) == [.resume(id: conversation)])
        // The handshake makes it idle; the history comes first and replaces what was shown.
        #expect(await eventually { await h.status("a") == .idle })
        #expect(await eventually { await h.timelineIds("a") == ["old-1", "new-1"] })
        #expect(stub.calls.histories == 1)
        // Only a session a restart or a crash took away is resumed.
        #expect(await h.engine.handle(.resumeSession(sessionId: "b")) == [.error("session is not interrupted")])
        #expect(await h.engine.handle(.resumeSession(sessionId: "a")) == [.error("session is not interrupted")])
        #expect(await h.engine.handle(.resumeSession(sessionId: "zz")) == [.error("unknown session")])
        #expect(h.recorder.specs.count == 1)
    }

    @Test func aDriverWithoutHistoryLeavesTheConversationAsItIsAndASecondRunIsNotSeededAgain() async throws {
        let (first, second) = (StubAgent(), StubAgent())
        second.past = [TimelineItem(id: "old-1", at: Date(timeIntervalSince1970: 1), kind: .userMessage(text: "x"))]
        let h = try await EngineHarness(
            restoring: [working("a")], cause: .hostCrash, drivers: StubDrivers([first, second]).drivers
        ) { h in try h.store.setConversation(conversation, sessionId: "a") }
        defer { h.cleanup() }
        #expect(await h.engine.handle(.resumeSession(sessionId: "a")) == [])
        #expect(first.calls.histories == 1)
        #expect(await h.timelineIds("a") == [LiveTimeline.noticePrefix + "1"])
        first.emit(.exited(AgentExit(status: 1, signal: nil, reason: .crashed, stderrTail: "")))
        #expect(await eventually { await h.status("a") == .errored })
        // This run has driven the session: what its timeline holds is the engine's own.
        #expect(await h.engine.handle(.resumeSession(sessionId: "a")) == [])
        #expect(second.calls.histories == 0)
        #expect(await h.timelineIds("a") == [LiveTimeline.noticePrefix + "1", LiveTimeline.noticePrefix + "2"])
    }

    @Test func aDoubleResumeSpawnsOnce() async throws {
        let stub = StubAgent()
        stub.holdsStart = true
        let drivers = StubDrivers([stub, StubAgent()])
        let h = try await EngineHarness(restoring: [working("a")], cause: .hostCrash, drivers: drivers.drivers)
        defer { h.cleanup() }
        let first = Task { await h.engine.resumeInterrupted("a") }
        #expect(await eventually { stub.startEntered })
        let second = Task { await h.engine.resumeInterrupted("a") }
        try await Task.sleep(for: .milliseconds(50))
        stub.release()
        #expect(await first.value == [])
        #expect(await second.value == [])
        #expect(drivers.launched.count == 1)
    }

    @Test func autoResumeResumesWhatARestartInterrupted() async throws {
        let h = try await EngineHarness(restoring: [working("a"), idle("b")], cause: .reboot, drivers: StubDrivers([StubAgent()]).drivers)
        defer { h.cleanup() }
        #expect(await SessionRecovery.resumeAll(using: h.engine, log: { _ in }) == 1)
        #expect(h.recorder.specs.map(\.sessionId) == ["a"])
        // One that cannot be resumed is logged and not counted: here no driver is left for it.
        try h.store.upsert(working("c").inProject(h.project).with(status: .interrupted, lastActivity: h.clock.now))
        #expect(await eventually { await h.status("a") == .idle })
        let lines = DriveLog()
        #expect(await SessionRecovery.resumeAll(using: h.engine, log: lines.sink) == 0)
        #expect(lines.contains("auto-resume of session c failed"))
    }

    @Test func orphansOfTheLastRunAreKilledAndEveryRecordedProcessIsForgotten() async throws {
        let started = Date(timeIntervalSince1970: 1_800_000_000.25)
        let killed = KillLog()
        let probe = OrphanReaper.Probe(
            startTime: { $0 == 4_100_000 ? started : nil }, executable: { _ in "/opt/claude/bin/claude" },
            pgid: { $0 }, killGroup: { group, signal in killed.add(group, signal) })
        let h = try await EngineHarness(restoring: [working("a"), idle("b")], cause: .hostCrash, orphanProbe: probe) { h in
            try h.store.saveProcess(
                ProcessIdentity(pid: 4_100_000, pgid: 4_100_000, startedAt: started), executable: "/opt/claude/bin/claude", sessionId: "a")
            try h.store.saveProcess(
                ProcessIdentity(pid: 4_100_001, pgid: 4_100_001, startedAt: started), executable: "/opt/claude/bin/claude", sessionId: "b")
        }
        defer { h.cleanup() }
        #expect(killed.all == ["4100000:\(SIGKILL)"])
        #expect(try h.store.recordedProcesses().isEmpty)
    }

    @Test func aStartedAgentsProcessIsRecordedAsTheKernelNamesItAndForgottenWhenItExits() async throws {
        let probe = OrphanReaper.Probe(
            startTime: { _ in nil }, executable: { $0 == ScriptedTransport.defaultIdentity.pid ? "/real/bin/node" : nil },
            pgid: { _ in nil }, killGroup: { _, _ in })
        let script = DriveScripts.claude([.expectAny(capture: [:]), .exit(0, stderr: "")])
        let h = try await EngineHarness(scripts: ["claude": script], orphanProbe: probe)
        defer { h.cleanup() }
        let events = await h.subscribe()
        let reply = await h.engine.handle(.startSession(projectPath: h.project, prompt: nil, permissionMode: .rules, agent: .claude))
        #expect(reply.isStarted)
        let id = DriveScripts.sessionId(1)
        let recorded = try #require(try h.store.recordedProcesses().first)
        #expect(recorded.sessionId == id)
        #expect(recorded.identity == ScriptedTransport.defaultIdentity)
        #expect(recorded.executable == "/real/bin/node")
        let session = try #require(await h.sessions().first)
        _ = try await h.engine.ensureRunning(session).send(
            AgentInput(clientId: UUID(), text: "bye", mentions: [], queueForNextTurn: false))
        #expect(await eventually { await h.status(id) == .interrupted })
        #expect(try h.store.recordedProcesses().isEmpty)
        events.cancel()
    }

    @Test func storeFailuresAtStartAreLoggedNotFatalForTheReaper() async throws {
        let lines = DriveLog()
        let h = try EngineHarness(log: lines.sink)
        defer { h.cleanup() }
        try h.addSession(status: .idle)
        try h.store.rawDatabase.execute("ALTER TABLE sessions RENAME COLUMN pid TO gone")
        try await h.engine.start()
        #expect(lines.contains("looking for orphaned agents failed"))
        // A process that cannot be recorded could never be found again: the launch fails
        // and the agent is stopped. Whether the store refuses, or the program has no name.
        let scripted = try EngineHarness(log: lines.sink)
        defer { scripted.cleanup() }
        let cold = try scripted.addSession(id: DriveScripts.sessionId(1), status: .idle)
        try scripted.store.rawDatabase.execute("ALTER TABLE sessions RENAME COLUMN pgid TO gone")
        await #expect(throws: AgentFailure.refused(HostEngine.storeCode)) { try await scripted.engine.ensureRunning(cold) }
        #expect(lines.contains("recording the process of session \(DriveScripts.sessionId(1)) failed"))
        #expect(scripted.recorder.stops == 1)
        let nameless = try EngineHarness(orphanProbe: .none)
        defer { nameless.cleanup() }
        let unnamed = try nameless.addSession(id: DriveScripts.sessionId(1), status: .idle)
        await #expect(throws: AgentFailure.refused(HostEngine.unrecordedCode)) { try await nameless.engine.ensureRunning(unnamed) }
        #expect(nameless.recorder.stops == 1)
        #expect(await nameless.engine.liveSessionIds.isEmpty)
        let stub = StubAgent()
        let other = try EngineHarness(log: lines.sink, drivers: StubDrivers([stub]).drivers)
        defer { other.cleanup() }
        let session = try other.addSession(status: .idle)
        try other.store.rawDatabase.execute("ALTER TABLE sessions RENAME COLUMN pgid TO gone")
        _ = try await other.engine.ensureRunning(session)
        stub.emit(.exited(AgentExit(status: 0, signal: nil, reason: .requested, stderrTail: "")))
        #expect(await eventually { lines.contains("forgetting the process of session s-1 failed") })
    }
}

/// What a probe was asked to kill.
final class KillLog: @unchecked Sendable {
    private let lock = NSLock()
    private var kills: [String] = []
    var all: [String] { lock.withLock { kills } }
    func add(_ group: Int32, _ signal: Int32) { lock.withLock { kills.append("\(group):\(signal)") } }
}
