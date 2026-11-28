import Foundation
import MCProtocol
import Testing
@testable import MCHost

// MARK: - Subscriptions (Review Focus #3)

@Suite struct HostEngineSubscriptionTests {
    @Test func aSnapshotComesFirstThenLiveEvents() async throws {
        try await withHarness { h in
            try h.addSession()
            let recorder = await h.subscribe()
            #expect(await recorder.waitFor { !$0.isEmpty })
            guard case .event(let seq, .snapshot(let sessions, let pending, _, _)) = try #require(recorder.messages.first) else {
                Issue.record("expected a snapshot first")
                return
            }
            #expect(sessions.map(\.id) == ["s-1"])
            #expect(pending.isEmpty)
            #expect(seq == (try h.store.events(after: 0).last?.0))

            _ = await h.engine.handleHook(h.event(.stop))
            #expect(await recorder.waitFor { $0.count == 2 })
            guard case .event(let liveSeq, .sessionUpdated) = recorder.messages[1] else {
                Issue.record("expected a live event")
                return
            }
            #expect(liveSeq > seq)
        }
    }

    /// Review Focus #3: a client that slept reconnects with an old cursor and gets the
    /// current state as a snapshot: nothing pending is lost and nothing resolved repeats.
    @Test func reconnectingWithAnOldCursorGetsTheCurrentState() async throws {
        try await withHarness { h in
            try h.addSession()
            let laptop = await h.subscribe()
            #expect(await laptop.waitFor { !$0.isEmpty })
            let cursor = laptop.messages.compactMap { message -> Int64? in
                if case .event(let seq, _) = message { return seq }
                return nil
            }.last
            laptop.cancel()
            #expect(await eventually { await h.engine.subscriberCount == 0 })

            let studio = await h.subscribe()
            let (resolvedTask, resolved) = try await pendingRequest(h, studio)
            _ = await h.engine.handle(.decide(id: resolved.id, verdict: .allow, message: nil))
            _ = await resolvedTask.value
            let (pendingTask, pending) = try await pendingRequest(h, studio)

            for staleCursor in [cursor, nil, Int64(0), Int64.max] {
                let back = StreamRecorder(await h.engine.subscribe(from: staleCursor))
                #expect(await back.waitFor { !$0.isEmpty })
                guard case .snapshot(_, let pendingNow, _, _) = try #require(back.events.first) else {
                    Issue.record("expected a snapshot")
                    return
                }
                #expect(pendingNow.map(\.id) == [pending.id])
                back.cancel()
            }
            _ = await h.engine.handle(.decide(id: pending.id, verdict: .deny, message: nil))
            _ = await pendingTask.value
        }
    }

    @Test func snapshotsAreStoredAndPrunedAtMostOncePerMinute() async throws {
        try await withHarness(eventsKept: 2) { h in
            try h.addSession()
            for _ in 0..<5 {
                _ = await h.engine.handleHook(h.event(.stop))
                _ = await h.engine.handleHook(h.event(.stopFailure))
            }
            let first = await h.subscribe()
            #expect(await first.waitFor { !$0.isEmpty })
            // Pruned to the last two events, ending with the stored snapshot.
            let afterFirst = try h.store.events(after: 0)
            #expect(afterFirst.count == 2)
            #expect(afterFirst.last.map { $0.1.isSnapshot } == true)

            _ = await h.engine.handleHook(h.event(.stop))
            let second = await h.subscribe()
            #expect(await second.waitFor { !$0.isEmpty })
            guard case .event(let seq, .snapshot) = try #require(second.messages.first) else {
                Issue.record("expected a snapshot")
                return
            }
            #expect(seq == (try h.store.events(after: 0).last?.0))
            #expect(try h.store.events(after: 0).filter { $0.1.isSnapshot }.count == 1)

            h.clock.advance(by: 61)
            let third = await h.subscribe()
            #expect(await third.waitFor { !$0.isEmpty })
            // A new snapshot is stored; pruning keeps everything from the previous snapshot.
            let stored = try h.store.events(after: 0)
            #expect(stored.count == 3)
            #expect(stored.filter { $0.1.isSnapshot }.count == 2)
            #expect(stored.last.map { $0.1.isSnapshot } == true)
        }
    }

    /// I2: a snapshot carries at most the 200 oldest pending decisions.
    @Test func snapshotsHoldAtMostTheOldestPendingDecisions() async throws {
        try await withHarness { h in
            let base = h.clock.now
            for index in 0..<300 {
                try h.store.insert(DecisionRecord(
                    id: UUID(), sessionId: "s-1", requestId: "r-\(index)", toolName: "Bash", headline: "h",
                    detail: String(repeating: "d", count: 4096), status: .pending, decidedBy: nil, reason: nil,
                    createdAt: base.addingTimeInterval(Double(300 - index)), decidedAt: nil))
            }
            let recorder = await h.subscribe()
            #expect(await recorder.waitFor { !$0.isEmpty })
            guard case .snapshot(_, let pending, _, _) = try #require(recorder.events.first) else {
                Issue.record("expected a snapshot")
                return
            }
            #expect(pending.count == HostEngine.maxSnapshotPending)
            #expect(Set(pending.map(\.requestId)) == Set((100..<300).map { "r-\($0)" }))
        }
    }

    @Test func cancellingASubscriptionRemovesIt() async throws {
        try await withHarness { h in
            let recorder = await h.subscribe()
            #expect(await h.engine.subscriberCount == 1)
            recorder.cancel()
            #expect(await eventually { await h.engine.subscriberCount == 0 })
        }
    }

    @Test func aSubscriberThatFallsBehindIsDisconnected() async throws {
        try await withHarness { h in
            try h.addSession()
            let stream = await h.engine.subscribe(from: nil)
            for index in 0...HostEngine.subscriberBuffer {
                _ = await h.engine.handleHook(h.event(index.isMultiple(of: 2) ? .stop : .stopFailure))
            }
            #expect(await h.engine.subscriberCount == 0)
            var count = 0
            for await _ in stream { count += 1 }
            #expect(count == HostEngine.subscriberBuffer)
        }
    }
}

// MARK: - Store failures fail safe

@Suite struct HostEngineFailureTests {
    @Test func aDecisionThatCannotBeRecordedGetsNoDecision() async throws {
        try await withHarness { h in
            try h.addSession()
            try h.breakTable("decisions")
            #expect(await h.engine.handleHook(h.permission(tool: "Read", input: .object([:]))).verdict == nil)
            #expect(await h.engine.handleHook(h.permission()).verdict == nil)
        }
    }

    @Test func aDecisionThatCannotBeAnnouncedGetsNoDecisionAndIsExpired() async throws {
        try await withHarness { h in
            try h.addSession()
            let envelope = h.permission()
            try h.breakTable("events")
            #expect(await h.engine.handleHook(envelope).verdict == nil)
            #expect(try h.store.decision(requestId: envelope.requestId.uuidString)?.status == .expired)
        }
    }

    @Test func storeFailuresInSessionsAreReported() async throws {
        try await withHarness { h in
            try h.addSession()
            try h.breakUpdates("sessions")
            try h.breakTable("sessions")
            #expect(await h.engine.handleHook(h.event(.stop)).verdict == nil)
            #expect(try h.session()?.status == .working)
            #expect(await h.engine.handle(.startSession(projectPath: h.projectPath, prompt: nil)) == [.error("could not start session")])
            // M2: nothing is started for a session that could not be stored.
            #expect(h.runner.calls.isEmpty)
        }
    }

    /// M4: the decision took effect, so the decider is not told it failed.
    @Test func aFailedAnnouncementOfADecisionStillSucceeds() async throws {
        try await withHarness { h in
            try h.addSession()
            let recorder = await h.subscribe()
            let (task, record) = try await pendingRequest(h, recorder)
            try h.breakTable("events")
            #expect(await h.engine.handle(.decide(id: record.id, verdict: .allow, message: nil)).isEmpty)
            #expect(try h.store.decision(requestId: record.requestId)?.status == .allowed)
            // The waiting hook still gets the recorded decision.
            #expect(await task.value.verdict == .allow)
        }
    }

    @Test func aStoreThatCannotResolveReportsAnError() async throws {
        try await withHarness { h in
            try h.addSession()
            let recorder = await h.subscribe()
            let (task, record) = try await pendingRequest(h, recorder)
            try h.breakUpdates("decisions")
            #expect(await h.engine.handle(.decide(id: record.id, verdict: .allow, message: nil)) == [.error("store failure")])
            task.cancel()
            _ = await task.value
        }
    }

    @Test func aSnapshotThatCannotBeStoredEndsTheSubscription() async throws {
        try await withHarness { h in
            try h.breakTable("events")
            let recorder = await h.subscribe()
            #expect(await recorder.waitUntilFinished())
            #expect(recorder.messages.isEmpty)
        }
    }

    @Test func retireReportsAStoreFailure() async throws {
        try await withHarness { h in
            try h.addSession()
            try h.store.rawDatabase.execute(
                "CREATE TRIGGER fail_delete BEFORE DELETE ON sessions BEGIN SELECT RAISE(ABORT, 'broken'); END")
            #expect(await h.engine.handle(.retire(sessionId: "s-1")) == [.error("store failure")])
        }
    }

    @Test func graceExpiryToleratesAStoreFailure() async throws {
        try await withHarness(gracePeriod: .milliseconds(30)) { h in
            try h.addSession()
            let recorder = await h.subscribe()
            let (task, _) = try await pendingRequest(h, recorder)
            try h.breakUpdates("decisions")
            task.cancel()
            _ = await task.value
            try await Task.sleep(for: .milliseconds(150))
            #expect(try h.store.pendingDecisions().count == 1)
        }
    }

    @Test func startReconcileReportsAStoreFailure() async throws {
        try await withHarness { h in
            try h.addSession()
            try h.breakUpdates("sessions")
            await #expect(throws: StoreError.self) { try await h.engine.start() }
        }
    }

    @Test func listingSessionsFailingGivesNoDecision() async throws {
        try await withHarness { h in
            try h.addSession()
            try h.store.rawDatabase.execute("DROP TABLE sessions")
            #expect(await h.engine.handleHook(h.permission()).verdict == nil)
            #expect(await h.engine.handle(.sendText(sessionId: "s-1", text: "x")) == [.error("store failure")])
        }
    }
}
