import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// What a live agent's events change: the session, its timeline and its pending decisions.
@Suite struct DriveEventTests {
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
        // A turn reported for a session without a live agent has no conversation to store.
        await h.engine.handle(.turnStarted(id: "t"), from: "nobody")
        #expect(try h.store.launch(sessionId: "nobody")?.conversationId == nil)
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
        stub.conversation = "77777777-7777-4777-8777-777777777777"
        let lines = DriveLog()
        let h = try await stubHarness([stub], log: lines.sink)
        defer { h.cleanup() }
        let id = try await h.start()
        #expect(await eventually { (try? h.store.launch(sessionId: id)?.launchedVersion) == "2.1.332" })
        try h.breakUpdates("sessions")
        stub.emit(readyEvent("77777777-7777-4777-8777-777777777777", version: "2.2.0"))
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
}
