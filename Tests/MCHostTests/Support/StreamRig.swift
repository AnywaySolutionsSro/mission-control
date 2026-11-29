import Foundation
import Synchronization
import MCProtocol
@testable import MCHost

/// An agent streaming answers through the real `TimelineService` to one watcher, whose
/// outbox is the real `OutboundScheduler` (squashing included) behind a `DegradedLink`, on
/// the link's virtual clock. Nothing sleeps: the rig steps the link a millisecond at a time
/// and wakes the service's paced pushes itself (`TimelineService.pushDue`).
///
/// The client end decodes what arrives in order, joins pieces, applies items and appends as
/// the app does, and checks every append's offset.
struct StreamRig {
    /// The watcher: today's client (appends, pieces, adaptive pacing) or an older one.
    enum Client {
        case current, older
    }

    /// What one run measured.
    struct Result {
        enum Metric {
            case firstTokenOnScreen, approvalCardOnScreen
        }

        var expectedText = ""
        var finalText = ""
        /// Lines that waited in the push lane, at most, at any step.
        var maxQueuedMessages = 0
        /// Timeline lines about the streamed items that reached the client, per second streamed.
        var updatesPerSecond = 0.0
        /// Bytes of every line but pongs that reached the client.
        var bytesReceived = 0
        var firstTokens: [Duration] = []
        var approvals: [Duration] = []
        /// Appends whose offset did not match what the client held (must stay 0).
        var mismatches = 0
        var appendsReceived = 0
        /// When the service handed the client a whole streamed item, by item.
        var wholeItemsHandedOut: [String: [Duration]] = [:]
        /// The client was cut off for falling behind.
        var cutOff = false

        func p95(_ metric: Metric) -> Duration { Self.percentile(samples(metric), 0.95) }
        func median(_ metric: Metric) -> Duration { Self.percentile(samples(metric), 0.5) }

        private func samples(_ metric: Metric) -> [Duration] {
            metric == .firstTokenOnScreen ? firstTokens : approvals
        }

        static func percentile(_ values: [Duration], _ share: Double) -> Duration {
            let sorted = values.sorted()
            guard !sorted.isEmpty else { return .seconds(3_600) }
            return sorted[min(sorted.count - 1, max(Int((Double(sorted.count) * share).rounded(.up)) - 1, 0))]
        }
    }

    var link: DegradedLink
    var client: Client = .current
    /// How long each answer streams before the next one starts.
    var answerLength: Duration = .milliseconds(2_500)
    /// How often the agent's text reaches the service.
    var deltaEvery: Duration = .milliseconds(10)
    /// How long the link may drain after the agent stops.
    var drain: Duration = .seconds(10)

    /// The outbox as the service sees it: what it delivered, and the room it is told of.
    private final class Box: Sendable {
        struct State {
            var delivered: [ServerMessage] = []
            var room = Int.max
            var backlog = 0
        }

        let state = Mutex(State())
    }

    /// Streams `seconds` of text at `charactersPerSecond`, an approval card every second, then
    /// lets the link drain.
    func stream(seconds: Int, charactersPerSecond: Int) async -> Result {
        var linkCopy = link
        linkCopy.recordsLines = true
        var run = linkCopy.run()
        let box = Box()
        let clock = Mutex(run.now)
        let service = TimelineService(
            roots: [:], locate: { _ in nil }, makeParser: TimelineService.parser(for:),
            sleep: { _ in try await Task.sleep(for: .seconds(86_400)) }, now: { clock.withLock { $0 } }, log: { _ in })
        let timelineClient = TimelineClient(
            room: { box.state.withLock { $0.room } }, backlog: { box.state.withLock { $0.backlog } },
            pacing: client == .current ? .adaptive : .slow, appends: client == .current
        ) { message in
            box.state.withLock { $0.delivered.append(message) }
            return true
        }
        let session = SessionInfo(
            id: "s", name: "s", projectPath: "/work/stream", status: .working, lastActivity: Date(timeIntervalSince1970: 0), task: nil)
        await service.ingest(sessionId: "s", items: [], reset: true)
        await service.watch(session, after: nil, client: timelineClient)

        var result = Result()
        var mirror = Mirror()
        var agent = Agent(charactersPerSecond: charactersPerSecond, answerLength: answerLength)
        var approvals: [(line: Data, at: Duration)] = []
        let end = Duration.seconds(seconds)
        let drained = end + drain
        var nextDelta = Duration.zero
        var nextApproval = Duration.milliseconds(1_000)
        var steps = 0
        while run.elapsed < drained {
            if run.elapsed <= end, run.elapsed >= nextDelta {
                let item = agent.advance(to: run.elapsed)
                await service.ingest(sessionId: "s", items: [item], reset: false)
                nextDelta += deltaEvery
            }
            if run.elapsed < end, run.elapsed >= nextApproval {
                let line = Self.approval(approvals.count)
                run.scheduler.enqueue(line, in: .urgent)
                approvals.append((line, run.elapsed))
                nextApproval += .milliseconds(1_000) + .milliseconds(37 * (approvals.count % 7))
            }
            if steps % 100 == 0 { await service.tick("s") }
            steps += 1
            await service.pushDue("s")
            for message in box.state.withLock({ state in defer { state.delivered = [] }; return state.delivered }) {
                note(handedOut: message, at: run.elapsed, into: &result)
                result.cutOff = !enqueue(message, into: &run.scheduler) || result.cutOff
            }
            result.maxQueuedMessages = max(result.maxQueuedMessages, run.scheduler.count(in: .push))
            run.step()
            clock.withLock { $0 = run.now }
            box.state.withLock {
                $0.backlog = run.scheduler.count(in: .push)
                $0.room = max(OutboundScheduler.Lane.push.capacity / 2 - $0.backlog, 0)
            }
        }
        await service.remove(sessionId: "s")
        for (at, line) in run.received {
            mirror.receive(line, at: at, agent: agent, into: &result)
        }
        result.approvals = approvals.map { probe in run.arrivals[probe.line].map { $0 - probe.at } ?? drained }
        result.firstTokens = agent.started.compactMap { id, at in mirror.firstSeen[id].map { $0 - at } }
        result.updatesPerSecond = Double(mirror.updates) / Double(seconds)
        result.expectedText = agent.items.map(\.text).joined(separator: "\n\n")
        result.finalText = agent.items.map { mirror.texts[$0.id] ?? "" }.joined(separator: "\n\n")
        return result
    }

    private func note(handedOut message: ServerMessage, at now: Duration, into result: inout Result) {
        guard case .timeline(_, let items, _) = message else { return }
        for item in items { result.wholeItemsHandedOut[item.id, default: []].append(now) }
    }

    /// Into the push lane as `ClientWriter` queues it: in pieces when too long for a client
    /// that joins them, else squashed. False when the lane had no room (the client would be
    /// cut off).
    private func enqueue(_ message: ServerMessage, into scheduler: inout OutboundScheduler) -> Bool {
        guard scheduler.hasRoom(in: .push), let line = ControlServer.encode(message) else { return false }
        if client == .current, let parts = LineParts.split(line, id: UUID()) {
            for part in parts.compactMap(ControlServer.encode) { scheduler.enqueue(part, in: .push) }
        } else {
            scheduler.enqueue(squashing: message, line: line, in: .push, encode: ControlServer.encode)
        }
        return true
    }

    /// A decision card as the event stream carries it; each one distinct.
    static func approval(_ index: Int) -> Data {
        let record = DecisionRecord(
            id: UUID(), sessionId: "s", requestId: "r-\(index)", toolName: "Bash", headline: "Run tests",
            detail: "swift test", status: .pending, decidedBy: nil, reason: nil,
            createdAt: Date(timeIntervalSince1970: Double(index)), decidedAt: nil)
        return ControlServer.encode(.event(seq: Int64(index + 1), .decisionCreated(record)))!
    }
}

/// The agent: answer after answer, each `answerLength` long, at `charactersPerSecond`.
private struct Agent {
    let charactersPerSecond: Int
    let answerLength: Duration
    private(set) var items: [(id: String, text: String)] = []
    /// When the service first read text of each answer.
    private(set) var started: [String: Duration] = [:]
    private var produced = 0

    init(charactersPerSecond: Int, answerLength: Duration) {
        self.charactersPerSecond = charactersPerSecond
        self.answerLength = answerLength
    }

    /// The current answer as it stands at `now`.
    mutating func advance(to now: Duration) -> TimelineItem {
        // An answer ends at its last instant: the next starts just after.
        let index = Int(max(now - .nanoseconds(1), .zero) / answerLength)
        while items.count <= index {
            items.append(("a-\(items.count)", ""))
        }
        let total = Int(Double(charactersPerSecond) * (now / .seconds(1)))
        let more = max(total - produced, 0)
        produced += more
        if items[index].text.isEmpty, more > 0 { started[items[index].id] = now }
        items[index].text += Self.text(count: more, from: items[index].text.count)
        return TimelineItem(id: items[index].id, at: Date(timeIntervalSince1970: Double(index)), kind: .assistantText(text: items[index].text))
    }

    /// Prose with a quote, an accent and a newline now and then.
    static func text(count: Int, from start: Int) -> String {
        let words = ["the", "\"quoted\"", "café", "streaming", "answer", "line\n", "of", "text"]
        var out = ""
        var position = start
        while out.count < count {
            let word = words[(position / 7) % words.count] + " "
            out += word
            position += word.count
        }
        return String(out.prefix(count))
    }
}

/// The client end: what it holds of each item, as the app applies the lines.
private struct Mirror {
    var texts: [String: String] = [:]
    var firstSeen: [String: Duration] = [:]
    var updates = 0
    private var assembler = LineAssembler()

    mutating func receive(_ received: Data, at: Duration, agent: Agent, into result: inout Result) {
        result.bytesReceived += received.count
        guard var message = try? LineCodec.decode(ServerMessage.self, from: received) else { return }
        if case .linePart(let id, let index, let last, let text) = message {
            guard let line = try? assembler.take(id: id, index: index, last: last, text: text),
                  let whole = try? LineCodec.decode(ServerMessage.self, from: line) else { return }
            message = whole
        }
        switch message {
        case .timeline(_, let items, let reset):
            if reset { texts = [:] }
            for item in items {
                guard case .assistantText(let text) = item.kind else { continue }
                apply(item.id, text: text, at: at)
            }
        case .timelineAppend(_, let itemId, let offset, let text):
            result.appendsReceived += 1
            guard let held = texts[itemId], held.unicodeScalars.count == offset else {
                result.mismatches += 1
                return
            }
            apply(itemId, text: held + text, at: at)
        default:
            return
        }
    }

    private mutating func apply(_ id: String, text: String, at: Duration) {
        updates += 1
        texts[id] = text
        if !text.isEmpty, firstSeen[id] == nil { firstSeen[id] = at }
    }
}

private typealias Result = StreamRig.Result
