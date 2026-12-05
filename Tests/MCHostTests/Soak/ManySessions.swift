import Foundation
import MCProtocol
import Synchronization
@testable import MCHost

/// Many sessions streaming at once to one laptop (spec §7a row 10, §8a.7): each session's
/// events go through its own `LiveTimeline` into one `TimelineService`, which pushes to one
/// client through a real `ClientOutbox` with adaptive pacing and appends, as `mc-relay`'s
/// client is served. The link drains the outbox after every round of the virtual clock.
///
/// For every line of every session it notes when the line arrived and when the client
/// first held its text, both on the virtual clock.
final class ManySessions {
    struct Report: Sendable {
        /// Per session: the delay of the first line of each item, and of every line.
        var firstLineDelays: [String: [Duration]] = [:]
        var lineDelays: [String: [Duration]] = [:]
        /// The most messages the outbox held at once, per session and in all.
        var maxQueuedPerSession: [String: Int] = [:]
        var maxQueued = 0
        var cutOff = false
        var linesLeftWaiting = 0
    }

    /// One line of an item, waiting for the client to hold `length` scalars of its text.
    private struct Waiting {
        let length: Int
        let at: Duration
        let first: Bool
    }

    static let step: Duration = .milliseconds(5)
    static let itemPause: Duration = .milliseconds(120)

    let clock = VirtualClock()
    let outbox = ClientOutbox()
    let service: TimelineService
    /// Messages the outbox took, and how many of them the link has carried.
    private let sent = Tally()
    private var carried = 0
    private var link: AsyncStream<ServerMessage>.Iterator
    private let sessions: [String]
    private var live: [String: LiveTimeline] = [:]
    private var waiting: [String: [Waiting]] = [:]
    private var held: [String: Int] = [:]
    private var report = Report()

    init(count: Int) {
        let clock = clock
        service = TimelineService(
            sleep: { _ in try await Task.sleep(for: .seconds(86_400)) }, now: { clock.instant }, log: { _ in })
        sessions = (1...count).map { "soak-\($0)" }
        link = outbox.messages.makeAsyncIterator()
    }

    static func run(sessions: Int, items: Int, deltas: Int) async -> Report {
        let soak = ManySessions(count: sessions)
        return await soak.run(items: items, deltas: deltas)
    }

    private func run(items: Int, deltas: Int) async -> Report {
        let client = TimelineClient(
            id: outbox.id, room: { [outbox] in outbox.room }, backlog: { [outbox] in outbox.backlog }, pacing: .adaptive,
            appends: true,
            deliver: { [outbox, sent] message in
                guard outbox.send(message) else { return false }
                sent.add()
                return true
            })
        for id in sessions {
            await service.watch(Self.info(id), after: nil, client: client)
        }
        await drain()
        // The user opened the sessions before the agents began.
        clock.advance(Self.itemPause)
        for item in 0..<items {
            for piece in 0..<deltas { await round(item: item, piece: piece) }
            await finishItems(item, deltas: deltas)
        }
        report.cutOff = outbox.isClosed
        report.linesLeftWaiting = waiting.values.reduce(0) { $0 + $1.count }
        for id in sessions { await service.remove(sessionId: id) }
        return report
    }

    /// Every session's agent writes one delta; the service pushes what its pace allows.
    private func round(item: Int, piece: Int) async {
        for id in sessions {
            let text = piece == 0 ? "[\(id).\(item)]" : LoadLines.word
            let itemId = "\(id)-\(item)"
            held[itemId] = held[itemId] ?? 0
            waiting[itemId, default: []].append(
                Waiting(length: expectedLength(itemId, adding: text), at: clock.now, first: piece == 0))
            let items = live[id, default: LiveTimeline()].apply(.textDelta(itemId: itemId, text: text), at: clock.date)
            await store(items, of: id)
        }
        clock.advance(Self.step)
        await flushAll()
    }

    /// Each session's item ends with its final version, after a pause.
    private func finishItems(_ item: Int, deltas: Int) async {
        for id in sessions {
            let itemId = "\(id)-\(item)"
            let text = "[\(id).\(item)]" + String(repeating: LoadLines.word, count: max(deltas - 1, 0))
            let items = live[id, default: LiveTimeline()].apply(
                .item(TimelineItem(id: itemId, at: clock.date, kind: .assistantText(text: text))), at: clock.date)
            await store(items, of: id)
        }
        await flushAll()
        // The agent thinks before its next message.
        clock.advance(Self.itemPause)
    }

    private var lengths: [String: Int] = [:]

    private func expectedLength(_ itemId: String, adding text: String) -> Int {
        let length = lengths[itemId, default: 0] + text.unicodeScalars.count
        lengths[itemId] = length
        return length
    }

    private func store(_ items: [TimelineItem], of id: String) async {
        guard !items.isEmpty else { return }
        await service.ingest(sessionId: id, items: items, reset: false)
        await drain()
    }

    /// The engine's flushes that came due, the service's paced pushes that came due (its
    /// own `sleep` never ends here), its tick every `interval`, then the link.
    private func flushAll() async {
        let ticks = clock.now >= nextTick
        if ticks { nextTick = clock.now + TimelineService.Settings().interval }
        for id in sessions {
            let due = live[id, default: LiveTimeline()].flush(at: clock.date)
            await store(due, of: id)
            await service.pushDue(id)
            if ticks { await service.tick(id) }
        }
        await drain()
    }

    private var nextTick: Duration = .zero

    /// The writer reports what waits (`ClientOutbox.notePushBacklog`), then the link takes
    /// everything the outbox holds and the client applies it.
    private func drain() async {
        let waiting = sent.count - carried
        outbox.notePushBacklog(waiting)
        var queued: [String: Int] = [:]
        var pending: [ServerMessage] = []
        for _ in 0..<waiting {
            guard let message = await link.next() else { break }
            pending.append(message)
        }
        carried += pending.count
        outbox.notePushBacklog(0)
        report.maxQueued = max(report.maxQueued, pending.count)
        for message in pending {
            guard let session = Self.session(of: message) else { continue }
            queued[session, default: 0] += 1
            apply(message)
        }
        for (id, count) in queued { report.maxQueuedPerSession[id] = max(report.maxQueuedPerSession[id] ?? 0, count) }
    }

    private func apply(_ message: ServerMessage) {
        switch message {
        case .timeline(let session, let items, _):
            for item in items {
                guard case .assistantText(let text) = item.kind else { continue }
                reached(item.id, length: text.unicodeScalars.count, session: session)
            }
        case .timelineAppend(let session, let itemId, let offset, let text):
            reached(itemId, length: offset + text.unicodeScalars.count, session: session)
        default:
            break
        }
    }

    /// The client now holds `length` scalars of the item: every line up to there arrived.
    private func reached(_ itemId: String, length: Int, session: String) {
        held[itemId] = max(held[itemId] ?? 0, length)
        var lines = waiting[itemId] ?? []
        while let line = lines.first, line.length <= held[itemId]! {
            let delay = clock.now - line.at
            report.lineDelays[session, default: []].append(delay)
            if line.first { report.firstLineDelays[session, default: []].append(delay) }
            lines.removeFirst()
        }
        waiting[itemId] = lines
    }

    static func session(of message: ServerMessage) -> String? {
        switch message {
        case .timeline(let session, _, _), .timelineAppend(let session, _, _, _): session
        default: nil
        }
    }

    static func info(_ id: String) -> SessionInfo {
        SessionInfo(
            id: id, name: id, projectPath: "/tmp/octopod-soak", status: .working, lastActivity: Date(timeIntervalSince1970: 0),
            task: nil, agent: .claude)
    }

    /// The `p`-th percentile (0…1) of `values`; zero for none.
    static func percentile(_ values: [Duration], _ p: Double) -> Duration {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return .zero }
        return sorted[min(Int((Double(sorted.count) * p).rounded(.up)) - 1, sorted.count - 1)]
    }
}

/// A count that a `@Sendable` closure adds to.
final class Tally: Sendable {
    private let value = Mutex(0)
    var count: Int { value.withLock { $0 } }
    func add() { value.withLock { $0 += 1 } }
}
