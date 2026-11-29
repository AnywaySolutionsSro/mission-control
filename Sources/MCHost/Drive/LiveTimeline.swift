import Foundation
import MCProtocol

/// One session's live conversation, as its driver streams it: turns `item` and `textDelta`
/// events into the `TimelineItem`s to store (spec §4.5). A pure value; `TimelineService`'s
/// caller owns one per session and passes the clock in, so a replay of the same events at
/// the same times rebuilds the same items with the same ids.
///
/// - The first delta of an item is returned at once; later ones grow the item and are
///   returned at most every `flushInterval` (spec §8a.2), from `apply` when one is due then,
///   else from `flush`.
/// - Streamed text is the agent's: it is kept raw (bounded), so an escape sequence split
///   across deltas is still recognised, and sanitized as a whole before it is returned.
/// - An item with a streamed item's id is the final version: it replaces the streamed one
///   and later deltas for that id are dropped. An item may replace one of another kind.
/// - `closeOpenItems` ends a turn that died: running tool calls fail, unsent text goes out,
///   and one notice says why.
struct LiveTimeline {
    /// Spec §8a: the first delta of an item is not held back; later ones wait this long.
    static let flushInterval: TimeInterval = 0.05
    /// A streamed or stored message is cut here (UTF-8 bytes), with an ellipsis.
    static let maxTextBytes = 256 << 10
    /// Raw text kept per stream. Escapes and hidden scalars drop out when sanitized, so more
    /// than `maxTextBytes` is kept, but not without bound: past this, deltas are dropped.
    static let maxRawBytes = 4 * maxTextBytes
    /// Streams, running tool calls and finished streams followed at once; past this the
    /// oldest is forgotten (it stays in the store as it was last returned).
    static let maxTracked = 1_024
    /// A notice is one thin row.
    static let maxNoticeLength = 200

    private struct Stream {
        /// When its first delta came: the item's time.
        let at: Date
        var raw = ""
        var rawBytes = 0
        /// Deltas were dropped at `maxRawBytes`.
        var cut = false
        var pushedAt: Date
        /// Grown since it was last returned.
        var dirty = false

        /// Keeps `text` unless the raw text would pass `maxRawBytes`; from then on it is cut.
        mutating func append(_ text: String) {
            let bytes = text.utf8.count
            guard !cut, rawBytes + bytes <= LiveTimeline.maxRawBytes else {
                cut = true
                return
            }
            raw += text
            rawBytes += bytes
        }
    }

    private var streams = Recent<Stream>(capacity: maxTracked)
    private var running = Recent<(at: Date, call: ToolCall)>(capacity: maxTracked)
    /// Streams whose final item came: their late deltas are dropped.
    private var finished = Recent<Void>(capacity: maxTracked)
    private var notices = 0

    /// Items ready to store now. Events other than `item` and `textDelta` add none.
    mutating func apply(_ event: AgentEvent, at now: Date) -> [TimelineItem] {
        switch event {
        case .item(let item): [receive(item)]
        case .textDelta(let itemId, let text): grow(itemId, by: text, at: now)
        default: []
        }
    }

    /// The grown items whose interval has passed, in the order their streams began.
    mutating func flush(at now: Date) -> [TimelineItem] {
        var due: [TimelineItem] = []
        for (id, var stream) in streams.entries where stream.dirty && Self.isDue(stream, at: now) {
            stream.dirty = false
            stream.pushedAt = now
            streams.set(id, stream)
            due.append(Self.item(id, stream))
        }
        return due
    }

    /// The turn died: unsent text, then every running tool call as failed, then a notice
    /// with `reason` (its id from a per-session counter: `notice-1`, `notice-2`, …).
    mutating func closeOpenItems(reason: String, at now: Date) -> [TimelineItem] {
        var closed: [TimelineItem] = []
        for (id, stream) in streams.removeAll() {
            finished.set(id, ())
            if stream.dirty { closed.append(Self.item(id, stream)) }
        }
        for (id, open) in running.removeAll() {
            closed.append(TimelineItem(id: id, at: open.at, kind: .toolCall(open.call.failed)))
        }
        notices += 1
        let text = TextSanitizer.plain(reason, maxLength: Self.maxNoticeLength)
        closed.append(TimelineItem(id: "notice-\(notices)", at: now, kind: .notice(text: text)))
        return closed
    }

    // MARK: - Items and deltas

    private mutating func receive(_ item: TimelineItem) -> TimelineItem {
        if streams.remove(item.id) != nil { finished.set(item.id, ()) }
        if case .toolCall(let call) = item.kind, call.status == .running {
            running.set(item.id, (item.at, call))
        } else {
            running.remove(item.id)
        }
        return Self.sanitized(item)
    }

    private mutating func grow(_ id: String, by text: String, at now: Date) -> [TimelineItem] {
        guard finished[id] == nil else { return [] }
        // A delta for a running tool's id makes it text: the tool is no longer open.
        running.remove(id)
        guard var stream = streams[id] else {
            var fresh = Stream(at: now, pushedAt: now)
            fresh.append(text)
            streams.set(id, fresh)
            return [Self.item(id, fresh)]
        }
        stream.append(text)
        stream.dirty = !Self.isDue(stream, at: now)
        if !stream.dirty { stream.pushedAt = now }
        streams.set(id, stream)
        return stream.dirty ? [] : [Self.item(id, stream)]
    }

    private static func isDue(_ stream: Stream, at now: Date) -> Bool {
        now >= stream.pushedAt.addingTimeInterval(flushInterval)
    }

    private static func item(_ id: String, _ stream: Stream) -> TimelineItem {
        let raw = stream.cut ? stream.raw + "…" : stream.raw
        return TimelineItem(id: id, at: stream.at, kind: .assistantText(text: TextSanitizer.multiline(raw, maxBytes: maxTextBytes)))
    }

    /// The item with its text sanitized and bounded. Tool calls and plans come bounded from
    /// the driver's mapper and pass as they are.
    private static func sanitized(_ item: TimelineItem) -> TimelineItem {
        let kind: TimelineItem.Kind = switch item.kind {
        case .userMessage(let text): .userMessage(text: clean(text))
        case .assistantText(let text): .assistantText(text: clean(text))
        case .notice(let text): .notice(text: clean(text))
        case .toolCall, .plan, .unknown: item.kind
        }
        return TimelineItem(id: item.id, at: item.at, kind: kind)
    }

    private static func clean(_ text: String) -> String {
        TextSanitizer.multiline(text, maxBytes: maxTextBytes)
    }
}

private extension ToolCall {
    /// The same call, ended as failed.
    var failed: ToolCall {
        ToolCall(
            toolUseId: toolUseId, name: name, summary: summary, detail: detail, status: .failed, durationMs: durationMs,
            filePath: filePath, linesAdded: linesAdded, linesRemoved: linesRemoved, question: question,
            parentToolUseId: parentToolUseId, userModified: userModified)
    }
}

/// Values by id in insertion order, at most `capacity`: past it, the oldest is forgotten.
private struct Recent<Value> {
    let capacity: Int
    private(set) var keys: [String] = []
    private var values: [String: Value] = [:]

    init(capacity: Int) {
        self.capacity = capacity
    }

    subscript(key: String) -> Value? { values[key] }

    /// Stores `value`; a new key goes last.
    mutating func set(_ key: String, _ value: Value) {
        guard values.updateValue(value, forKey: key) == nil else { return }
        keys.append(key)
        if keys.count > capacity { values[keys.removeFirst()] = nil }
    }

    @discardableResult
    mutating func remove(_ key: String) -> Value? {
        guard let value = values.removeValue(forKey: key) else { return nil }
        keys.removeAll { $0 == key }
        return value
    }

    /// Every entry in insertion order.
    var entries: [(String, Value)] {
        keys.map { ($0, values[$0]!) }
    }

    /// Every entry in insertion order; none is left.
    mutating func removeAll() -> [(String, Value)] {
        let all = entries
        keys = []
        values = [:]
        return all
    }
}
