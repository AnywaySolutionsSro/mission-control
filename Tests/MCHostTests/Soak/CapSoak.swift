import Foundation
import MCProtocol
@testable import MCHost

/// One turn that never ends and writes more than every cap holds (spec §6a.2, §8a.2): the
/// journal's 8 MiB ring and its 64 MiB of essential records, and the host timeline's 32 MiB.
/// No checkpoint can help, as no turn ends. The real `Journal`, `ClaudeSession`,
/// `LiveTimeline` and `TimelineService` run as in `Soak`.
///
/// The agent first streams one reply in large deltas (ephemeral records, through the ring),
/// then writes whole replies of `replyBytes` until the journal refuses one: at its cap the
/// broker stops taking the agent's output (nothing is dropped to make room).
final class CapSoak {
    struct Report: Sendable {
        /// The numbers of the streamed reply's `stream_event` lines (its start, its block's
        /// start, its deltas): the ephemeral records.
        var deltaSeqs: ClosedRange<Int64> = 0...0
        var maxEssentialBytes = 0
        var maxEphemeralBytes = 0
        var refusals: [String] = []
        /// Replies the journal took, in order, and the ids the replay holds.
        var accepted: [String] = []
        var replayIds: Set<String> = []
        var replayHasHandshake = false
        var replayGaps: [ClosedRange<Int64>] = []
        /// A write of the host past the agent's cap (an answer, an interrupt) still lands.
        var hostWriteAtCap = false
        var maxTimelineBytes = 0
        var timelineIds: [String] = []
    }

    /// The caps and the load that passes them.
    struct Scale: Sendable {
        var journal: JournalLimits
        /// The host timeline's byte cap (`TimelineService.Settings.maxSessionBytes`).
        var timelineBytes: Int
        var deltaBytes: Int
        var deltas: Int
        var replyBytes: Int

        /// The real caps: 64 MiB, the 8 MiB ring, 32 MiB of timeline.
        static let real = Scale(
            journal: JournalLimits(), timelineBytes: TimelineStore.defaultMaxBytes, deltaBytes: 64 << 10, deltas: 200,
            replyBytes: 200 << 10)
        /// The same shape at a thirty-second of the size: the gate's run.
        static let small = Scale(
            journal: JournalLimits(segmentBytes: 64 << 10, essentialBytes: 2 << 20, ephemeralBytes: 256 << 10),
            timelineBytes: 1 << 20, deltaBytes: 4 << 10, deltas: 200, replyBytes: 16 << 10)
    }

    static let maxReplies = 1_000

    let scale: Scale
    let clock = VirtualClock()
    let broker: SoakBroker
    var host: SoakHost
    var report = Report()

    private init(scale: Scale) async throws {
        self.scale = scale
        broker = try SoakBroker(clock: clock, limits: scale.journal)
        var settings = TimelineService.Settings()
        settings.maxSessionBytes = scale.timelineBytes
        host = try await SoakHost.launch(broker: broker, clock: clock, seed: [], settings: settings)
    }

    static func run(_ scale: Scale) async throws -> Report {
        let soak = try await CapSoak(scale: scale)
        try await soak.begin()
        try await soak.streamThroughTheRing()
        try await soak.fillTheJournal()
        await soak.check()
        await soak.host.quit()
        return soak.report
    }

    private func begin() async throws {
        let id = LoadLines.clientId(turn: 1)
        _ = try await host.session.send(AgentInput(clientId: id, text: "Write a great deal.", mentions: [], queueForNextTurn: false))
        for line in Soak.opening(id, "Write a great deal.") { broker.agentWrites(line) }
    }

    private func streamThroughTheRing() async throws {
        let id = "msg_ring"
        let piece = String(repeating: "x", count: scale.deltaBytes)
        // Every `stream_event` line is ephemeral: the message's start and its block's too.
        let first = broker.lastSeq + 1
        broker.agentWrites(LoadLines.messageStart(id))
        broker.agentWrites(LoadLines.blockStart(id))
        for _ in 0..<scale.deltas {
            broker.agentWrites(LoadLines.delta(id, piece))
            note()
        }
        report.deltaSeqs = first...broker.lastSeq
        broker.agentWrites(LoadLines.assistant(id, "streamed"))
        try await host.drain(until: { if case .item(let row) = $0 { row.id == id + ":t0" } else { false } })
        await sample()
    }

    private func fillTheJournal() async throws {
        let text = String(repeating: "word ", count: scale.replyBytes / 5)
        for index in 0..<Self.maxReplies {
            let id = "msg_cap_\(index)"
            let before = broker.tally.refusals.count
            broker.agentWrites(LoadLines.assistant(id, text + String(index)))
            note()
            guard broker.tally.refusals.count == before else { return }
            report.accepted.append(id + ":t0")
            try await host.drain(until: { if case .item(let row) = $0 { row.id == id + ":t0" } else { false } })
            if index % 10 == 0 { await sample() }
        }
    }

    private func note() {
        let bytes = broker.journalBytes
        report.maxEssentialBytes = max(report.maxEssentialBytes, bytes.essential)
        report.maxEphemeralBytes = max(report.maxEphemeralBytes, bytes.ephemeral)
    }

    private func sample() async {
        let bytes = await host.timeline.storedBytes(Soak.sessionId) ?? 0
        report.maxTimelineBytes = max(report.maxTimelineBytes, bytes)
    }

    private func check() async {
        await sample()
        report.refusals = broker.tally.refusals
        report.hostWriteAtCap = broker.hostWrites(
            Data(#"{"type":"control_request","request_id":"octopod_cap","request":{"subtype":"interrupt"}}"#.utf8), id: UUID())
        let replay = broker.replay()
        report.replayGaps = replay?.gaps ?? []
        report.replayHasHandshake = replay?.records.prefix(2).map(\.seq) == [1, 2]
        report.replayIds = Set((replay?.records ?? []).compactMap { record in
            let json = try? JSONDecoder().decode(JSONValue.self, from: record.line)
            guard json?["type"]?.stringValue == "assistant", let id = json?["message"]?["id"]?.stringValue else { return nil }
            return id + ":t0"
        })
        report.timelineIds = (await host.timeline.heldItems(Soak.sessionId) ?? []).map(\.id)
    }
}
