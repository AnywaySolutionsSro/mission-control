import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// Spec §7a row 9: the disk fills while journaling. Sessions pause instead of losing data, a
/// banner and a push say why, and they continue when space returns. The host's own record
/// failing to write stops nothing either.
@Suite(.timeLimit(.minutes(1))) struct DiskFullEngineTests {
    private func paused(_ events: [AgentEvent]) -> [SessionPause?] {
        events.compactMap { event in
            if case .notice(.paused(let reason)) = event { return .some(reason) }
            return nil
        }
    }

    @Test func aFullDiskPausesSessionsSaysWhyAndRecovers() async throws {
        let (stub, second) = (StubAgent(), StubAgent())
        let h = try await stubHarness([stub, second])
        defer { h.cleanup() }
        let id = try await h.start()
        let other = try await h.start()
        let pushesBefore = h.poster.posted.count

        stub.emit(.notice(.paused(.diskFull)))
        #expect(await eventually { await h.engine.lifecycleState(id)?.paused == .diskFull })
        #expect(await h.timelineItems(id).last?.kind == .notice(text: HostEngine.diskFullNotice))
        #expect(await eventually { h.poster.posted.last?.contains("disk is full") == true })
        #expect(await h.engine.handle(.sendText(sessionId: id, text: "x")) == [.error("The Studio's disk is full. Sessions are paused.")])
        #expect(stub.calls.sends.isEmpty)
        // A repeated report changes nothing; a second session pausing pushes nothing more.
        stub.emit(.notice(.paused(.diskFull)))
        second.emit(.notice(.paused(.diskFull)))
        #expect(await eventually { await h.engine.lifecycleState(other)?.paused == .diskFull })
        #expect(await h.timelineItems(id).filter { $0.kind == .notice(text: HostEngine.diskFullNotice) }.count == 1)
        #expect(h.poster.posted.count == pushesBefore + 1)

        stub.emit(.notice(.paused(nil)))
        #expect(await eventually { await h.engine.lifecycleState(id)?.paused == nil })
        #expect(await h.timelineItems(id).last?.kind == .notice(text: HostEngine.resumedNotice))
        #expect(await h.engine.handle(.sendText(sessionId: id, text: "x")) == [])
        #expect(stub.calls.sends == ["x"])
        // A reason this version does not know pauses too, in general words.
        stub.emit(.notice(.paused(.unknown)))
        #expect(await eventually { await h.engine.lifecycleState(id)?.paused == .unknown })
        #expect(await h.engine.handle(.sendText(sessionId: id, text: "y")) == [.error(HostEngine.pausedNotice)])
        // The agent is gone: so is the pause; a new broker says again.
        second.emit(.exited(crashExit))
        #expect(await eventually { await h.engine.lifecycleState(other)?.paused == nil })
    }

    @Test func theDriversTellWhatTheBrokerSays() async throws {
        let (claude, journal) = DurableHarness.make(replay: "claude/journal-idle")
        try await claude.start()
        for state in [BrokerDegradation.diskFull, .journalFull, nil, .unknown] { journal.degrade.yield(state) }
        let told = await SessionHarness.events(claude) { $0 == .notice(.paused(.unknown)) }
        await claude.detach()
        // After it let go, nothing more is told.
        await claude.tellPause(.diskFull)
        #expect(paused(told + (await SessionHarness.allEvents(claude))) == [.diskFull, nil, nil, .unknown])

        let (codex, rpc) = CodexDurable.make(replay: "codex/journal-answered-approval")
        let events = CodexEvents(codex.events)
        try await codex.start()
        rpc.degrade.yield(.diskFull)
        rpc.degrade.yield(nil)
        #expect(await events.wait { self.paused($0) == [.diskFull, nil] })
        await codex.detach()
        await codex.tellPause(.diskFull)
        #expect(paused(events.all) == [.diskFull, nil])
    }

    @Test func thePauseTravelsAndAnOlderOrNewerPeerIsUnderstood() throws {
        let state = SessionLifecycleState(
            sessionId: "s", needsLogin: false, model: nil, effort: nil, restartAvailable: false, busy: false, paused: .diskFull)
        let data = try JSONEncoder().encode(state)
        #expect(try JSONDecoder().decode(SessionLifecycleState.self, from: data) == state)
        let crashed = SessionLifecycleState(
            sessionId: "s", needsLogin: false, model: "opus", effort: "high", restartAvailable: true, busy: true, crashed: true)
        #expect(try JSONDecoder().decode(SessionLifecycleState.self, from: JSONEncoder().encode(crashed)) == crashed)
        // An older host sends no pause; a newer one may name a reason this version lacks.
        let older = #"{"sessionId":"s","needsLogin":false,"restartAvailable":false,"busy":false}"#
        let old = try JSONDecoder().decode(SessionLifecycleState.self, from: Data(older.utf8))
        #expect(old.paused == nil && !old.crashed)
        let newer = #"{"sessionId":"s","needsLogin":false,"restartAvailable":false,"busy":false,"paused":"quotaExceeded"}"#
        #expect(try JSONDecoder().decode(SessionLifecycleState.self, from: Data(newer.utf8)).paused == .unknown)
    }

    @Test func aPauseMapsOnlyWhatTheUserCanSee() {
        #expect(SessionPause(BrokerDegradation.diskFull) == .diskFull)
        #expect(SessionPause(BrokerDegradation.unknown) == .unknown)
        #expect(SessionPause(BrokerDegradation.journalFull) == nil)
        #expect(SessionPause(nil) == nil)
        #expect(AttentionPush.pausedHeadline(.diskFull).contains("disk is full"))
        #expect(!AttentionPush.pausedHeadline(.unknown).isEmpty)
    }

    /// Store writes fail (as with SQLITE_FULL): no allow is sent, the conversation keeps
    /// streaming, clients hear once, and nothing crashes.
    @Test func theHostKeepsRunningWhenItsOwnStoreCannotWrite() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        try rig.h.breakTable("events")
        rig.stub.emit(.approval(Asked.tool()))
        #expect(await eventually { rig.stub.calls.answers == [.deny(message: HostEngine.unrecordedDenial)] })
        rig.stub.emit(.approval(Asked.tool(id: "r2")))
        #expect(await eventually { rig.stub.calls.answers.count == 2 })
        #expect(rig.stub.calls.answers.allSatisfy { AgentVerdict(answer: $0).verdict == .deny })
        rig.stub.emit(.item(TimelineItem(id: "still-1", at: rig.h.clock.now, kind: .assistantText(text: "still here"))))
        #expect(await eventually { await rig.h.timelineIds(rig.id).contains("still-1") })
        let told = rig.events.messages.filter { $0 == .error(HostEngine.storeWriteFailed) }
        #expect(told.count == 1)
        #expect(rig.lines.contains("the event log cannot be written"))

        // It can write again: the state ends, and a later failure is told again.
        try rig.h.store.rawDatabase.execute("DROP TRIGGER fail_events")
        rig.stub.emit(.approval(Asked.tool(id: "r3")))
        #expect(await eventually { await rig.h.pendingDecisions().count == 1 })
        try rig.h.breakTable("events")
        rig.stub.emit(.approval(Asked.tool(id: "r4")))
        #expect(await eventually { rig.events.messages.filter { $0 == .error(HostEngine.storeWriteFailed) }.count == 2 })
    }
}
