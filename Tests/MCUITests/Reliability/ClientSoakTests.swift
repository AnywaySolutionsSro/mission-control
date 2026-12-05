import Foundation
import MCProtocol
import Testing
@testable import MCHost
@testable import MCUI

/// The client's half of the soak (spec §7a row 10, §8a.2): one `AppModel` watching one
/// session for thousands of turns through `FlakyHost` (the Studio behind a link that drops,
/// on the model's own clock). The host's restarts and the link's drops come at the same
/// pace as in `SoakTests`; the user types while the link is down.
///
/// Each item grows `updatesPerItem` times before its final version, as the host's
/// coalesced pushes reach a laptop (spec §8a.2: at most every 50 ms).
@MainActor
final class ClientSoak {
    struct Report {
        var lostRows = 0
        var duplicatedRows = 0
        var maxClientBytes = 0
        var heldSendsAtEnd = 0
        var typed: [String] = []
        var agentRead: [String] = []
        var rowsHeld = 0
        /// Wall-clock cost of an update, fresh and aged: reported, not asserted (a busy
        /// machine moves it; the work counts below are the check).
        var firstTurnApplyMedian: Duration = .zero
        var lastTurnApplyMedian: Duration = .zero
        /// Rows the client built anew for its updates, summed over the probe turns: on a
        /// fresh client and on the aged one at its row cap.
        var freshWork = 0
        var agedWork = 0
        var maxPublishedRows = 0
    }

    struct Shape {
        var turns: Int
        var itemsPerTurn: Int
        var updatesPerItem: Int
        var hostRestartsEvery: Int
        var linkDropsEvery: Int
    }

    static let session = FlakyHost.session
    static let probeTurns = 15
    /// Words an item grows by at each update: 150 deltas of a word, over its updates.
    static let wordsPerItem = 150

    let shape: Shape
    let host = FlakyHost()
    private var report = Report()
    private var turn = 0
    /// Wall-clock time spent applying the agent's updates (the host's message to the
    /// model, as `AppModel.apply` takes it), not the soak's own bookkeeping.
    private var applying: Duration = .zero
    /// Rows built anew after each update (`TimelineStore.lastBuiltRowIds`: what the update
    /// made the client render again): its work per apply, which does not depend on how busy
    /// the machine is.
    private var work = 0
    /// The most rows the client published at once (`visibleRows`, its window).
    private var maxPublished = 0

    init(shape: Shape) {
        self.shape = shape
    }

    static func run(turns: Int, itemsPerTurn: Int, updatesPerItem: Int, hostRestartsEvery: Int, linkDropsEvery: Int) -> Report {
        let shape = Shape(
            turns: turns, itemsPerTurn: itemsPerTurn, updatesPerItem: updatesPerItem, hostRestartsEvery: hostRestartsEvery,
            linkDropsEvery: linkDropsEvery)
        let soak = ClientSoak(shape: shape)
        for _ in 0..<turns { soak.play() }
        soak.probeAging()
        return soak.finish()
    }

    /// One turn: the user's message, then the agent's items, each growing in place.
    private func play() {
        turn += 1
        let drops = turn % shape.linkDropsEvery == 0
        if drops {
            host.drop()
            // Typed while the link is down: held, and sent once it is back.
            say("While away \(turn).")
        }
        say("Turn \(turn): carry on.")
        for item in 0..<shape.itemsPerTurn {
            stream(item)
            if drops, item == shape.itemsPerTurn / 2 { host.restore() }
        }
        if turn % shape.hostRestartsEvery == 0 { restartHost() }
        // The peak is before the app's tick trims (`trimTimelines`, once a tick): what the
        // client held at its largest.
        if let store = host.model.selectedTimeline {
            report.maxClientBytes = max(report.maxClientBytes, TimelineMemory.bytes(of: store))
        }
        host.model.trimTimelines()
    }

    private func say(_ text: String) {
        report.typed.append(text)
        host.type(text)
    }

    private func stream(_ item: Int) {
        let id = "msg_\(turn)_\(item):t0"
        let per = max(Self.wordsPerItem / max(shape.updatesPerItem, 1), 1)
        for update in 1...max(shape.updatesPerItem, 1) {
            let text = "[t\(turn).i\(item)]" + String(repeating: " word", count: update * per)
            let began = ContinuousClock.now
            host.agentWrites(TimelineFixtures.assistant(id, Double(turn), text))
            applying += ContinuousClock.now - began
            if let store = host.model.selectedTimeline {
                work += store.lastBuiltRowIds.count
                maxPublished = max(maxPublished, store.visibleRows.count)
            }
            host.advance(0.05)
        }
        host.advance(0.12)
    }

    /// The app on the Studio restarted: the link drops, and the host comes back with the
    /// conversation it restored from the journal.
    private func restartHost() {
        let held = host.store.all.map(\.item)
        host.drop()
        host.restore(resetTo: held)
    }

    /// No slowdown with age: the cost of applying an update on this client (at its row cap)
    /// and on a fresh one, timed turn about at the end, so a busy machine slows both alike.
    private func probeAging() {
        let fresh = ClientSoak(shape: shape)
        var aged: [Duration] = []
        var young: [Duration] = []
        work = 0
        for _ in 0..<Self.probeTurns {
            aged.append(timedTurn())
            young.append(fresh.timedTurn())
        }
        report.agedWork = work
        report.freshWork = fresh.work
        report.maxPublishedRows = maxPublished
        report.firstTurnApplyMedian = young.sorted()[young.count / 2]
        report.lastTurnApplyMedian = aged.sorted()[aged.count / 2]
    }

    /// Plays the next turn and returns the time one update of it took to apply, on average.
    private func timedTurn() -> Duration {
        applying = .zero
        play()
        return applying / (shape.itemsPerTurn * shape.updatesPerItem)
    }

    /// The client's rows against the host's conversation: the rows it holds must be the
    /// host's newest items, each once, in order, with the same text.
    private func finish() -> Report {
        let rows = host.model.selectedTimeline?.rows ?? []
        let hostRows = host.store.all.suffix(rows.count).map { Self.row($0.item) }
        let mine = rows.map(Self.row)
        let wanted = Set(hostRows.map(\.id))
        report.rowsHeld = rows.count
        report.lostRows = hostRows.count { row in !mine.contains(row) }
        report.duplicatedRows = (mine.count - Set(mine.map(\.id)).count) + mine.count { !wanted.contains($0.id) }
        report.heldSendsAtEnd = host.model.held(for: Self.session).count
        report.agentRead = host.agentUserLines
        return report
    }

    private struct Row: Equatable {
        let id: String
        let text: String
    }

    private static func row(_ item: TimelineItem) -> Row {
        switch item.kind {
        case .userMessage(let text), .assistantText(let text), .notice(let text): Row(id: item.id, text: text)
        default: Row(id: item.id, text: "")
        }
    }

    private static func row(_ row: TimelineRow) -> Row {
        switch row {
        case .user(let id, _, let text), .assistant(let id, _, let text), .notice(let id, _, let text): Row(id: id, text: text)
        case .tools(let id, _): Row(id: id, text: "")
        }
    }
}

@MainActor
@Suite(.timeLimit(.minutes(10)))
struct ClientSoakTests {
    @Test func eightHoursOfTurnsStayWithinTheClientsCaps() {
        let r = ClientSoak.run(turns: 2_000, itemsPerTurn: 12, updatesPerItem: 6, hostRestartsEvery: 400, linkDropsEvery: 150)
        // Every row the host holds in the client's range is there, once, with its text.
        #expect(r.rowsHeld >= TimelineStore.Limits.trimmedItems)
        #expect(r.lostRows == 0)
        #expect(r.duplicatedRows == 0)
        // Every message typed, while connected or not, reached the agent once, in order.
        #expect(r.agentRead == r.typed)
        #expect(r.heldSendsAtEnd == 0)
        #expect(r.maxClientBytes <= FeelBudget.clientBytesPerSession)
        // No slowdown with age: an update at the row cap does at most twice the work it does
        // on a fresh client.
        #expect(r.freshWork > 0)
        #expect(r.agedWork <= r.freshWork * 2)
        // What it publishes stays the window, however long the conversation.
        #expect(r.maxPublishedRows <= TimelineStore.Limits.window + 1)
    }
}
