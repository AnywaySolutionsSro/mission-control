import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// I6: a restored session's history (the agent's own files) and its replay (the broker's
/// journal) meet by item id, never by the time on two clocks.
@Suite(.timeLimit(.minutes(1)))
struct RestoreHistoryTests {
    /// The journal's first record past the handshake was journaled at `start`.
    private static let start = Date(timeIntervalSince1970: 1_800_000_100)

    private static func item(_ id: String, _ at: Date, _ text: String = "x") -> TimelineItem {
        TimelineItem(id: id, at: at, kind: .assistantText(text: text))
    }

    private static func user(_ id: String, _ at: Date) -> TimelineItem {
        TimelineItem(id: id, at: at, kind: .userMessage(text: "go"))
    }

    private static func journal(from start: Date) -> TransportReplay {
        let records = [(1, Date(timeIntervalSince1970: 1_800_000_000)), (2, Date(timeIntervalSince1970: 1_800_000_000.5)), (3, start)]
            .map { JournalRecord(seq: Int64($0.0), direction: .agentToHost, at: $0.1, id: nil, line: Data("{}".utf8)) }
        return TransportReplay(records: records, gaps: [], exit: nil)
    }

    /// A session the first host ran a turn in, restored by a second host whose agent's files
    /// hold `past` and whose replay shows `replay`. The timeline the second host shows.
    private func restored(past: [TimelineItem], replay: [AgentEvent], journal: TransportReplay? = journal(from: start)) async throws -> [String] {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        try #require(rig.agents.last(of: id)).emit(.turnStarted(id: "t"))
        #expect(await eventually { (try? rig.store.launch(sessionId: id)?.conversationId) != nil })
        rig.agents.prepare = { stub in
            stub.past = past
            stub.journal = journal
            stub.replay = [.ready(DurableRig.ready)] + replay
        }
        rig.brokers.entries = [.live(sessionId: id, meta: FakeBrokers.meta(id))]
        let second = try await rig.host()
        return await rig.timelineIds(id, on: second)
    }

    @Test func aTranscriptStampedJustBeforeTheJournalShowsItsTurnOnce() async throws {
        let ms = 0.001
        let ids = try await restored(
            past: [Self.item("old", Self.start - 60), Self.item("u1", Self.start - ms), Self.item("m1:t0", Self.start - ms)],
            replay: [.item(Self.item("m1:t0", Self.start)), .item(Self.item("m1:t1", Self.start + 1))])
        #expect(ids == ["old", "u1", "m1:t0", "m1:t1"])
    }

    @Test func aReplayThatStartsMidTurnWithTheAgentsLineShowsTheTurnOnce() async throws {
        // A cut mid-turn: the replay's first record is the agent's (`in`), its message is in
        // the history too, stamped earlier than the journal took it.
        let ids = try await restored(
            past: [Self.item("u2", Self.start - 5), Self.item("m2:t0", Self.start - 2), Self.item("toolu_2", Self.start - 1)],
            replay: [.item(Self.item("m2:t0", Self.start)), .item(Self.item("toolu_2", Self.start + 1)), .item(Self.item("m2:t1", Self.start + 2))])
        #expect(ids == ["u2", "m2:t0", "toolu_2", "m2:t1"])
    }

    @Test func aClockThatSteppedBackLosesNothing() async throws {
        // The agent's files were stamped by a clock ahead of the journal's.
        let later = Self.start + 3_600
        let ids = try await restored(
            past: [Self.item("old", later), Self.item("u3", later + 1), Self.item("m3:t0", later + 2)],
            replay: [.item(Self.item("m3:t0", Self.start))])
        #expect(ids == ["old", "u3", "m3:t0"])
    }

    @Test func withNoIdInCommonTheJournalsTimeIsTheCut() async throws {
        let ids = try await restored(
            past: [Self.item("old", Self.start - 10), Self.item("x-late", Self.start + 1)],
            replay: [.item(Self.item("r-1", Self.start))])
        #expect(ids == ["old", "r-1"])
        // With no time to cut at, everything is kept: nothing is lost.
        let kept = try await restored(
            past: [Self.item("old", Self.start - 10), Self.item("x-late", Self.start + 1)],
            replay: [.item(Self.item("r-1", Self.start))], journal: nil)
        #expect(kept == ["old", "x-late", "r-1"])
        // And with nothing replayed, the whole history.
        let whole = try await restored(past: [Self.item("old", Self.start - 10), Self.item("x-late", Self.start + 1)], replay: [])
        #expect(whole == ["old", "x-late"])
    }

    /// ZF2: a second host that attaches to a session keeps the Supervisor's mark on the
    /// messages a grant sent, in the history and in the replay: the stored marks go in before
    /// the driver starts.
    @Test func anAttachKeepsTheSupervisorsMarks() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        try #require(rig.agents.last(of: id)).emit(.turnStarted(id: "t"))
        #expect(await eventually { (try? rig.store.launch(sessionId: id)?.conversationId) != nil })
        let marks = TimelineAuthorStore(store: rig.store)
        try marks.mark(.supervisor, sessionId: id, itemId: "g-past", at: Self.start)
        try marks.mark(.supervisor, sessionId: id, itemId: "g-live", at: Self.start)
        let past = [Self.user("g-past", Self.start - 10), Self.user("mine", Self.start - 5)]
        let live = Self.user("g-live", Self.start + 1)
        rig.agents.prepare = { stub in
            stub.past = past
            stub.journal = Self.journal(from: Self.start)
            stub.replay = [.ready(DurableRig.ready), .item(live)]
        }
        rig.brokers.entries = [.live(sessionId: id, meta: FakeBrokers.meta(id))]
        let second = try await rig.host()
        #expect(await rig.timelineIds(id, on: second) == ["g-past", "mine", "g-live"])
        let items = await second.timeline.heldItems(id) ?? []
        #expect(items.map(\.author) == [.supervisor, nil, .supervisor])
    }

    @Test func aReplayedInputStateTellsClientsNothing() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let host = try await rig.host()
        let id = try await rig.startSession(on: host)
        let message = UUID()
        await host.engine.trackMessage(message, sessionId: id)
        // The broker is lost and found again: the replay re-tells an old state of the message.
        rig.brokers.entries = [.live(sessionId: id, meta: FakeBrokers.meta(id))]
        rig.agents.prepare = { $0.replay = [.ready(DurableRig.ready), .inputState(clientId: message, .dropped)] }
        try #require(rig.agents.last(of: id)).lose(.unreachable)
        #expect(await eventually { await host.engine.isUnreachable(id) })
        let session = try #require(try rig.store.sessions().first)
        _ = try await host.engine.ensureRunning(session)
        #expect(await eventually { rig.agents.last(of: id)?.isAttached == true })
        #expect(await host.engine.messageState(message) == nil)
        // Live, the agent's word about it counts.
        try #require(rig.agents.last(of: id)).emit(.inputState(clientId: message, .delivered))
        #expect(await eventually { await host.engine.messageState(message) == .delivered })
    }
}
