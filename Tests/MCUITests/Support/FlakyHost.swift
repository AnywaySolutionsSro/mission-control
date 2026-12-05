import Foundation
import MCProtocol
@testable import MCHost
@testable import MCUI

/// A Studio behind a link that drops (spec §7a row 3), for one `AppModel`. The host side
/// keeps the conversation in the host's own `TimelineStore` and answers a watch as
/// `TimelineService` does: the changes after the client's `after`, or everything with
/// `reset` when it does not hold that id. It takes a repeated `clientId` once, as
/// `RecentInputs` does. While the link is down, what the host does reaches nobody, and a
/// message the model sends is lost.
///
/// Every step runs on the model's own clock: nothing sleeps and nothing races.
@MainActor
final class FlakyHost {
    /// What a scripted run asks of the link: every `drops` fraction of the script starts a
    /// drop lasting `seconds`.
    enum Link {
        case steady
        case drops(at: [Double], for: TimeInterval)
    }

    /// One scripted run: the client's rows and what it sent.
    struct Run {
        let rows: [TimelineRow]
        let sent: [ClientMessage]
    }

    static let session = Fixtures.sessions[0].id
    /// Each scripted event takes this long.
    static let step: TimeInterval = 0.1
    static let chunkItems = 256

    let model: AppModel
    let clock: TestClock
    private let sessions: [SessionInfo]
    private let pending: [DecisionRecord]
    let sent = SentMessages()
    private(set) var store = MCHost.TimelineStore(capacity: 5_000)
    private(set) var isUp = true
    /// The text of every message the agent was given, in order.
    private(set) var agentUserLines: [String] = []
    /// What the model sent while the link was down: it never arrived.
    private(set) var lost: [ClientMessage] = []
    private var inbox: [ClientMessage] = []
    private var watching: String?
    private var taken: Set<UUID> = []
    private var timers: [(due: Date, body: @MainActor () -> Void)] = []
    private var seq: Int64 = 0
    /// The next message the model sends is lost, and the link drops right after it.
    private var dropAfterNextSend = false
    /// A drop to apply at the next `pump`, never inside the model's own call.
    private var dropDue = false
    /// The next answer the host gives is lost, and the link drops right after it.
    private var dropAfterNextAnswer = false

    init(sessions: [SessionInfo] = Fixtures.sessions, pending: [DecisionRecord] = []) {
        let clock = TestClock()
        self.clock = clock
        self.sessions = sessions
        self.pending = pending
        model = AppModel(now: clock.date, clock: { clock.date })
        model.link.schedule = { [weak self] delay, body in
            guard let self else { return }
            timers.append((clock.date.addingTimeInterval(delay), body))
        }
        model.onSend = { [weak self] in self?.received($0) }
        restore()
        model.show(.sessions)
        model.select(session: Self.session)
        pump()
    }

    // MARK: The link

    func drop() {
        isUp = false
        watching = nil
        lost += inbox
        inbox = []
        // As `HostConnection` does: an ended link announces no features.
        model.apply(hostFeatures: [])
        model.apply(.reconnecting(attempt: 1))
    }

    /// The link is back: the state, the snapshot, the features, in the order the app sees
    /// them. With `resetTo`, the host restarted and holds only those items: the client's
    /// newest id is unknown to it.
    func restore(announcing features: Set<HostFeature> = HostFeature.current, resetTo items: [TimelineItem]? = nil) {
        if let items {
            store = MCHost.TimelineStore(capacity: 5_000)
            items.forEach { store.apply($0, bytes: 100) }
        }
        isUp = true
        model.apply(.connected)
        seq += 1
        model.apply(.event(seq: seq, .snapshot(sessions: sessions, pending: pending)))
        model.apply(hostFeatures: features)
        pump()
    }

    /// Types `text` into the session's composer and presses Return.
    func type(_ text: String) {
        model.setComposerDraft(text, for: Self.session)
        model.sendComposer()
        pump()
    }

    /// Moves the clock and runs what came due.
    func advance(_ seconds: TimeInterval) {
        clock.advance(seconds)
        let due = timers.filter { $0.due <= clock.date }
        timers.removeAll { $0.due <= clock.date }
        due.forEach { $0.body() }
    }

    func loseNextSend() {
        dropAfterNextSend = true
    }

    func loseNextAnswer() {
        dropAfterNextAnswer = true
    }

    // MARK: The host

    /// The agent writes `item`: stored, and shown to a watcher while the link is up.
    func agentWrites(_ item: TimelineItem) {
        store.apply(item, bytes: 100)
        guard isUp, watching == Self.session else { return }
        model.apply(.timeline(sessionId: Self.session, items: [item], reset: false))
        pump()
    }

    private func received(_ message: ClientMessage) {
        sent.record(message)
        guard isUp, !dropDue else { return lost.append(message) }
        if dropAfterNextSend {
            dropAfterNextSend = false
            dropDue = true
            return lost.append(message)
        }
        inbox.append(message)
    }

    /// Answers what the model sent, until it sends nothing more.
    func pump() {
        if dropDue {
            dropDue = false
            drop()
        }
        while isUp, !inbox.isEmpty {
            answer(inbox.removeFirst())
        }
    }

    private func answer(_ message: ClientMessage) {
        switch message {
        case .watchTimeline(let sessionId, let after):
            watching = sessionId
            let changes = after.flatMap { store.changes(after: $0) }
            let items = (changes ?? store.all).map(\.item)
            var first = true
            for start in stride(from: 0, to: max(items.count, 1), by: Self.chunkItems) {
                let chunk = Array(items[start..<min(start + Self.chunkItems, items.count)])
                guard first || !chunk.isEmpty else { continue }
                deliver(.timeline(sessionId: sessionId, items: chunk, reset: first && changes == nil))
                first = false
            }
        case .unwatchTimeline:
            watching = nil
        case .sendText(let sessionId, let text, let clientId, _, _, _):
            guard let clientId else { return }
            if taken.insert(clientId).inserted {
                agentUserLines.append(text)
                store.apply(TimelineItem(id: clientId.uuidString.lowercased(), at: clock.date, kind: .userMessage(text: text)), bytes: 100)
            }
            deliver(.inputState(sessionId: sessionId, clientId: clientId, state: .delivered))
            if let item = store.entry(clientId.uuidString.lowercased())?.item, watching == sessionId {
                deliver(.timeline(sessionId: sessionId, items: [item], reset: false))
            }
        default:
            break
        }
    }

    private func deliver(_ message: ServerMessage) {
        guard isUp else { return }
        if dropAfterNextAnswer {
            dropAfterNextAnswer = false
            return drop()
        }
        model.apply(message)
    }

    // MARK: Scripted runs

    /// A long turn: the user's ask, then twenty steps of streamed text (each answer grows
    /// five times in place) and a tool call that runs and finishes.
    static func longTurn() -> [TimelineItem] {
        var items = [TimelineFixtures.user("u-1", 0, "Fix every failing test, one by one.")]
        for step in 0..<20 {
            let at = TimeInterval(step * 10)
            for growth in 1...5 {
                let text = (1...growth).map { "Step \(step), part \($0)." }.joined(separator: " ")
                items.append(TimelineFixtures.assistant("a-\(step)", at, text))
            }
            let running = ToolCall(toolUseId: "toolu-\(step)", name: "Bash", summary: "swift test --filter T\(step)", status: .running)
            items.append(TimelineFixtures.tool("t-\(step)", at + 1, running))
            items.append(TimelineFixtures.tool("t-\(step)", at + 1, ToolCall(
                toolUseId: "toolu-\(step)", name: "Bash", summary: "swift test --filter T\(step)",
                detail: "passed", status: .succeeded, durationMs: 900)))
        }
        return items
    }

    /// Plays `script` over `link` and returns what the client shows at the end.
    static func run(script: [TimelineItem], link: Link) -> Run {
        let host = FlakyHost()
        let total = Double(script.count) * step
        var drops: [(start: TimeInterval, end: TimeInterval)] = []
        if case .drops(let fractions, let seconds) = link {
            drops = fractions.map { (total * $0, total * $0 + seconds) }
        }
        var elapsed: TimeInterval = 0
        for item in script {
            let down = drops.contains { elapsed >= $0.start && elapsed < $0.end }
            if down, host.isUp {
                host.drop()
            } else if !down, !host.isUp {
                host.restore()
            }
            host.agentWrites(item)
            host.advance(step)
            elapsed += step
        }
        if !host.isUp { host.restore() }
        return Run(rows: host.model.timelines[session]?.rows ?? [], sent: host.sent.all)
    }
}
