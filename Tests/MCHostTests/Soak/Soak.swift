import Foundation
import MCProtocol
@testable import MCHost

/// What a soak found (spec §7a row 10).
struct SoakReport: Sendable {
    var lostRows = 0
    var duplicatedRows = 0
    var answersWritten = 0
    var decisionsMade = 0
    var messagesSent = 0
    var messagesRead = 0
    var repeatedWrites = 0
    var journalRefusals: [String] = []
    /// What a restore got wrong (an answered request open again).
    var restoreProblems: [String] = []
    var badAppends = 0
    var maxJournalBytes = 0
    var maxHostTimelineBytes = 0
    var maxHostTimelineItems = 0
    var openCorrelatorEntriesAtEnd = 0
    var pendingApprovalsAtEnd = 0
    /// Wall-clock cost per line, fresh and aged: reported, not asserted (a busy machine
    /// moves it; the work counts are the check).
    var firstTurnApplyMedian: Duration = .zero
    var lastTurnApplyMedian: Duration = .zero
    /// The work of the probe turns, summed: the journal's I/O (bytes read and written,
    /// names listed) and the text sent to the client. On a fresh session and on the aged one.
    var freshWork = 0
    var agedWork = 0
    var hostRestarts = 0
    var linkDrops = 0
    var virtualTime: Duration = .zero
}

/// One session for hours, on a virtual clock (spec §7a row 10): a `LoadAgent` streams
/// turns through the real journal (`SoakBroker`), the real Claude driver, the real
/// `LiveTimeline` and the real `TimelineService` to a watching client (`SoakClient`). The
/// host quits and comes back (detach, attach, restore from the journal), the client's link
/// drops, the user answers approvals. Every cap is sampled as it goes.
///
/// What it leaves out: the engine's store and its approval broker (the soak decides each
/// approval itself, once), and the history a restarted host reads from the CLI's transcript,
/// which is modelled as the items the previous host held (`TimelineService.seed`).
final class Soak {
    struct Shape: Sendable {
        var turns: Int
        var itemsPerTurn: Int
        var deltasPerItem: Int
        var approvalsEvery: Int
        var hostRestartsEvery: Int
        var linkDropsEvery: Int
    }

    /// Streaming one item takes this long on the virtual clock, however many deltas it is
    /// cut into: twelve items a turn make a turn of about 16 s, 2 000 turns about 8.8 hours.
    static let itemStreamTime: Duration = .milliseconds(1_200)
    /// The pause at the end of an item: past `pushInterval`, so the final version is pushed.
    static let itemPause: Duration = .milliseconds(120)
    /// Turns timed at the end, alternately on the aged session and on a fresh one.
    static let probeTurns = 15
    static let sessionId = "soak-session"

    let shape: Shape
    let clock = VirtualClock()
    let broker: SoakBroker
    let watcher = SoakClient()
    var host: SoakHost
    var report = SoakReport()
    private var turnsPlayed = 0

    static func run(
        turns: Int, itemsPerTurn: Int, deltasPerItem: Int, approvalsEvery: Int, hostRestartsEvery: Int, linkDropsEvery: Int
    ) async throws -> SoakReport {
        let shape = Shape(
            turns: turns, itemsPerTurn: itemsPerTurn, deltasPerItem: deltasPerItem, approvalsEvery: approvalsEvery,
            hostRestartsEvery: hostRestartsEvery, linkDropsEvery: linkDropsEvery)
        let soak = try await Soak(shape: shape)
        try await soak.run()
        try await soak.probeAging()
        return await soak.finish()
    }

    private init(shape: Shape) async throws {
        self.shape = shape
        broker = try SoakBroker(clock: clock)
        host = try await SoakHost.launch(broker: broker, clock: clock, seed: [])
        await host.timeline.watch(SoakHost.info, after: nil, client: watcher.client)
    }

    private func run() async throws {
        for _ in 1...shape.turns {
            try await play(turn: turnsPlayed + 1)
            if turnsPlayed % 50 == 0 { await sample() }
        }
        await sample()
    }

    /// No slowdown with age: the cost of a turn per line, on this session after all its
    /// turns and on a fresh one, timed turn about at the end. Taken in turns, so a busy
    /// machine slows both alike; each side's median is kept.
    private func probeAging() async throws {
        let fresh = try await Soak(shape: shape)
        var aged: [Duration] = []
        var young: [Duration] = []
        let (agedStart, freshStart) = (work, fresh.work)
        for _ in 0..<Self.probeTurns {
            aged.append(try await timedTurn())
            young.append(try await fresh.timedTurn())
        }
        report.agedWork = work - agedStart
        report.freshWork = fresh.work - freshStart
        await fresh.host.quit()
        report.firstTurnApplyMedian = Self.median(young[...])
        report.lastTurnApplyMedian = Self.median(aged[...])
    }

    /// The work done so far: the journal's I/O and the text the client was sent. It counts,
    /// it does not time, so it is the same on an idle and on a busy machine.
    private var work: Int { broker.files.work + watcher.textBytes }

    /// Plays the next turn and returns its wall-clock cost per line the agent wrote.
    private func timedTurn() async throws -> Duration {
        let turn = turnsPlayed + 1
        let began = ContinuousClock.now
        try await play(turn: turn)
        return (ContinuousClock.now - began) / max(lines(of: turn), 1)
    }

    /// The lines the agent wrote in `turn`: what its cost is spread over.
    private func lines(of turn: Int) -> Int {
        shape.itemsPerTurn * (shape.deltasPerItem + 4) + 5 + (isApprovalTurn(turn) ? 3 : 0)
    }

    private func isApprovalTurn(_ turn: Int) -> Bool { turn % shape.approvalsEvery == 0 }

    // MARK: A turn

    private func play(turn: Int) async throws {
        turnsPlayed = turn
        let id = LoadLines.clientId(turn: turn)
        let prompt = "Turn \(turn): carry on."
        watcher.expect(id.uuidString.lowercased(), .kind(.userMessage(text: prompt)))
        let drops = turn % shape.linkDropsEvery == 0
        if drops { await dropLink() }
        _ = try await host.session.send(AgentInput(clientId: id, text: prompt, mentions: [], queueForNextTurn: false))
        report.messagesSent += 1
        for line in Self.opening(id, prompt) { broker.agentWrites(line) }
        for item in 0..<shape.itemsPerTurn {
            try await stream(turn: turn, item: item)
            if drops, item == shape.itemsPerTurn / 2 { await restoreLink() }
        }
        if isApprovalTurn(turn) { try await approve(turn: turn) }
        broker.agentWrites(LoadLines.result())
        try await host.drain(until: Self.isTurnEnd)
        clock.advance(Self.itemPause)
        await host.flush()
        _ = await host.session.checkpoint()
        if turn % shape.hostRestartsEvery == 0, !isApprovalTurn(turn) { try await restartHost() }
    }

    /// How a turn begins (Claude 2.1.332): the message is queued and started, `init`, and
    /// the message echoed back.
    static func opening(_ id: UUID, _ prompt: String) -> [String] {
        let uuid = id.uuidString.lowercased()
        return [
            #"{"type":"command_lifecycle","command_uuid":"\#(uuid)","state":"queued","session_id":"\#(LoadLines.session)"}"#,
            #"{"type":"command_lifecycle","command_uuid":"\#(uuid)","state":"started","session_id":"\#(LoadLines.session)"}"#,
            LoadLines.initLine(),
            #"{"type":"user","message":{"role":"user","content":"\#(prompt)"},"session_id":"\#(LoadLines.session)","parent_tool_use_id":null,"uuid":"\#(uuid)","isReplay":true}"#,
        ]
    }

    private func stream(turn: Int, item: Int) async throws {
        let id = LoadLines.itemId(turn: turn, item: item)
        let text = LoadLines.text(turn: turn, item: item, deltas: shape.deltasPerItem)
        watcher.expect(id, .kind(.assistantText(text: text)))
        for line in LoadLines.streamedItem(turn: turn, item: item, deltas: shape.deltasPerItem) {
            broker.agentWrites(line)
        }
        let step = Self.itemStreamTime / max(shape.deltasPerItem, 1)
        try await host.drain(until: { if case .item(let row) = $0 { row.id == id } else { false } }) { [clock] in
            clock.advance(step)
        }
        clock.advance(Self.itemPause)
        await host.flush()
    }

    /// The agent asks to run a tool; the user allows it once. Every `hostRestartsEvery`th
    /// turn the host quits on the way: with the card open (even restarts), or after the
    /// answer was written and before the agent went on (odd ones).
    private func approve(turn: Int) async throws {
        watcher.expect(LoadLines.toolId(turn: turn), .finishedTool)
        broker.agentWrites(LoadLines.toolUse(turn: turn))
        broker.agentWrites(LoadLines.permission(turn: turn))
        var request = try await host.drainApproval()
        let restarts = turn % shape.hostRestartsEvery == 0
        let restartsBefore = restarts && (turn / shape.hostRestartsEvery) % 2 == 0
        if restartsBefore {
            try await restartHost()
            request = try await host.openApproval(request.id)
        }
        try await host.session.answer(request.id, digest: nil, with: .allow(scope: .once, switchMode: nil))
        report.decisionsMade += 1
        if restarts, !restartsBefore {
            try await restartHost()
            let open = await host.session.openRequests
            if !open.isEmpty { report.restoreProblems.append("answered request open again after restore: \(open)") }
        }
        broker.agentWrites(LoadLines.toolResult(turn: turn))
    }

    // MARK: Interruptions

    /// The app quits and starts again: the driver lets go of the broker; a new host attaches,
    /// restores from the journal and seeds its timeline; the client watches it again.
    private func restartHost() async throws {
        report.hostRestarts += 1
        let held = await host.timeline.heldItems(Self.sessionId) ?? []
        await host.quit()
        host = try await SoakHost.attach(broker: broker, clock: clock, seed: held)
        await host.timeline.watch(SoakHost.info, after: watcher.lastId, client: watcher.client)
    }

    private func dropLink() async {
        report.linkDrops += 1
        await host.timeline.clientGone(watcher.id)
    }

    private func restoreLink() async {
        await host.timeline.watch(SoakHost.info, after: watcher.lastId, client: watcher.client)
    }

    // MARK: Measures

    private func sample() async {
        let bytes = await host.timeline.storedBytes(Self.sessionId) ?? 0
        let items = await host.timeline.itemCount(Self.sessionId) ?? 0
        report.maxHostTimelineBytes = max(report.maxHostTimelineBytes, bytes)
        report.maxHostTimelineItems = max(report.maxHostTimelineItems, items)
    }

    private func finish() async -> SoakReport {
        let tally = broker.tally
        report.maxJournalBytes = max(tally.maxBytes, broker.files.bytes)
        report.repeatedWrites = tally.repeatedWrites
        report.journalRefusals += tally.refusals
        report.answersWritten = broker.agent.answers.count { $0.hasPrefix("ask_") }
        report.messagesRead = broker.agent.messages.count
        report.lostRows = watcher.lost.count
        report.duplicatedRows = watcher.duplicated.count
        report.badAppends = watcher.badAppends
        report.openCorrelatorEntriesAtEnd = await host.session.correlator.count
        report.pendingApprovalsAtEnd = await host.session.openRequests.count
        report.virtualTime = clock.now
        await host.quit()
        return report
    }

    static func median(_ values: ArraySlice<Duration>) -> Duration {
        let sorted = values.sorted()
        return sorted.isEmpty ? .zero : sorted[sorted.count / 2]
    }

    static func isTurnEnd(_ event: AgentEvent) -> Bool {
        if case .turnEnded = event { true } else { false }
    }
}
