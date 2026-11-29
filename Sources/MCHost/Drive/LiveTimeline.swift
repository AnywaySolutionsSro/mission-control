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
///   A cut stream (at its raw bound, or with its shown text cut at the cap) never changes
///   again, so it is not returned again; nor is a stream whose shown text did not change
///   (deltas of escapes or hidden scalars only).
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
    /// Raw text kept across a session's streams (spec §8a.2: 32 MB of timeline per session).
    /// Past it the oldest other streams are closed as they stand.
    static let maxSessionRawBytes = 32 << 20
    /// Streams, running tool calls and finished streams followed at once; past this the
    /// oldest is forgotten (it stays in the store as it was last returned).
    static let maxTracked = 1_024
    /// A notice is one thin row.
    static let maxNoticeLength = 200
    /// What a notice says when the caller gave no reason.
    static let defaultNotice = "The turn ended early."
    /// Notice ids live apart from the agent's item ids.
    static let noticePrefix = "octopod-notice-"

    private var streams = Recent<StreamState>(capacity: maxTracked)
    private var running = Recent<(at: Date, call: ToolCall)>(capacity: maxTracked)
    /// Streams that ended (a final item, a close, a budget or tracking limit): their late
    /// deltas are dropped, so they cannot overwrite the stored item with a fragment.
    private var finished = Recent<Void>(capacity: maxTracked)
    /// Raw bytes held by every open stream.
    private(set) var rawBytes = 0
    /// Raw bytes the open streams moved to new storage as they grew. Growing in place keeps
    /// it linear in the bytes received; a copy of the text per delta would make it quadratic.
    var rawBytesCopied: Int { streams.keys.reduce(0) { $0 + streams[$1]!.copiedBytes } }
    private var notices = 0

    /// Items ready to store now. Events other than `item` and `textDelta` add none.
    mutating func apply(_ event: AgentEvent, at now: Date) -> [TimelineItem] {
        switch event {
        case .item(let item): receive(item)
        case .textDelta(let itemId, let text): grow(itemId, by: text, at: now)
        default: []
        }
    }

    /// The grown items whose interval has passed, in the order their streams began.
    mutating func flush(at now: Date) -> [TimelineItem] {
        var due: [TimelineItem] = []
        for id in streams.keys {
            if let item = streams.update(id, { $0.takeIfDue(id, at: now) }).flatMap({ $0 }) { due.append(item) }
        }
        return due
    }

    /// The turn died: unsent text, then every running tool call as failed, then a notice
    /// with `reason` (its id from a per-session counter: `octopod-notice-1`, `-2`, …).
    mutating func closeOpenItems(reason: String, at now: Date) -> [TimelineItem] {
        var closed: [TimelineItem] = []
        for (id, stream) in streams.removeAll() {
            if let item = retire(id, stream) { closed.append(item) }
        }
        for (id, open) in running.removeAll() {
            closed.append(TimelineItem(id: id, at: open.at, kind: .toolCall(open.call.with(status: .failed))))
        }
        notices += 1
        let text = TextSanitizer.plain(reason, maxLength: Self.maxNoticeLength)
        let notice = TimelineItem.Kind.notice(text: text.isEmpty ? Self.defaultNotice : text)
        closed.append(TimelineItem(id: Self.noticePrefix + String(notices), at: now, kind: notice))
        return closed
    }

    // MARK: - Items and deltas

    private mutating func receive(_ item: TimelineItem) -> [TimelineItem] {
        if let stream = streams.remove(item.id) { _ = retire(item.id, stream) }
        if case .toolCall(let call) = item.kind, call.status == .running {
            running.set(item.id, (item.at, call))
        } else {
            running.remove(item.id)
        }
        return [Self.sanitized(item)]
    }

    private mutating func grow(_ id: String, by text: String, at now: Date) -> [TimelineItem] {
        guard finished[id] == nil else { return [] }
        // A delta for a running tool's id makes it text: the tool is no longer open.
        running.remove(id)
        var out: [TimelineItem] = []
        // In place: the raw text is never copied per delta.
        if let grown = streams.update(id, { $0.grow(id, by: text, at: now) }) {
            rawBytes += grown.added
            if let item = grown.item { out.append(item) }
        } else {
            var fresh = StreamState(at: now)
            let started = fresh.start(id, with: text)
            rawBytes += started.added
            if let evicted = streams.set(id, fresh), let item = retire(evicted.0, evicted.1) { out.append(item) }
            out.append(started.item)
        }
        return out + keepWithinBudget(sparing: id)
    }

    /// Closes the oldest other streams, as they stand, until the session's raw text fits.
    private mutating func keepWithinBudget(sparing current: String) -> [TimelineItem] {
        var closed: [TimelineItem] = []
        while rawBytes > Self.maxSessionRawBytes, let oldest = streams.keys.first(where: { $0 != current }) {
            if let item = retire(oldest, streams.remove(oldest)!) { closed.append(item) }
        }
        return closed
    }

    /// The stream has ended: its late deltas are dropped, its text is released, and what it
    /// still had to show is returned.
    private mutating func retire(_ id: String, _ stream: StreamState) -> TimelineItem? {
        finished.set(id, ())
        rawBytes -= stream.rawBytes
        var last = stream
        return stream.dirty ? last.changedItem(id) : nil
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

    static func clean(_ text: String) -> String {
        TextSanitizer.multiline(text, maxBytes: maxTextBytes)
    }

    /// `raw` sanitized and cut at `maxTextBytes`, and whether it was cut. Sanitizing never
    /// lengthens text, so it runs in full and the cut is made here, where it is known exactly
    /// (a grapheme cluster of many bytes can end the kept text well before the cap).
    static func shown(_ raw: String) -> (text: String, truncated: Bool) {
        fitBytesReportingCut(TextSanitizer.multiline(raw, maxBytes: raw.utf8.count), limit: maxTextBytes)
    }

    /// `text` cut on a Character boundary to `limit` UTF-8 bytes, `…` included.
    static func fitBytesReportingCut(_ text: String, limit: Int) -> (text: String, truncated: Bool) {
        guard text.utf8.count > limit else { return (text, false) }
        let ellipsis = "…"
        var kept = ""
        var bytes = ellipsis.utf8.count
        for character in text {
            let size = character.utf8.count
            guard bytes + size <= limit else { break }
            kept.append(character)
            bytes += size
        }
        return (kept + ellipsis, true)
    }
}

/// One streamed message: its raw text and when it was last returned.
struct StreamState {
    /// When its first delta came: the item's time.
    let at: Date
    private(set) var raw = ""
    private(set) var rawBytes = 0
    /// Raw bytes moved to new storage as the text grew.
    private(set) var copiedBytes = 0
    /// It takes no more text: the raw bound was reached, or the shown text was cut.
    private(set) var cut = false
    /// The hash and byte count of the text last returned: an unchanged text is not
    /// returned again.
    private var shown: (hash: Int, bytes: Int)?
    private(set) var pushedAt: Date
    /// Grown since it was last returned.
    private(set) var dirty = false

    init(at: Date) {
        self.at = at
        pushedAt = at
    }

    /// The first delta: returned at once.
    mutating func start(_ id: String, with text: String) -> (item: TimelineItem, added: Int) {
        let added = append(text)
        return (render(id).item, added)
    }

    /// A later delta: the item when it is due, and the raw bytes kept. Nothing changes, and
    /// nothing is returned, once the stream is cut.
    mutating func grow(_ id: String, by text: String, at now: Date) -> (item: TimelineItem?, added: Int) {
        let wasCut = cut
        let added = append(text)
        guard added > 0 || cut != wasCut else { return (nil, 0) }
        dirty = true
        return (takeIfDue(id, at: now), added)
    }

    mutating func takeIfDue(_ id: String, at now: Date) -> TimelineItem? {
        guard dirty, now >= pushedAt.addingTimeInterval(LiveTimeline.flushInterval) else { return nil }
        dirty = false
        pushedAt = now
        return changedItem(id)
    }

    /// The item, unless its text is what was last returned.
    mutating func changedItem(_ id: String) -> TimelineItem? {
        let rendered = render(id)
        return rendered.changed ? rendered.item : nil
    }

    /// The sanitized item, and whether its text differs from the last one. A text that was
    /// cut marks the stream cut; a stream cut at its raw bound ends with an ellipsis.
    private mutating func render(_ id: String) -> (item: TimelineItem, changed: Bool) {
        let shown = LiveTimeline.shown(cut ? raw + "…" : raw)
        if shown.truncated { cut = true }
        let mark = (hash: shown.text.hashValue, bytes: shown.text.utf8.count)
        let changed = self.shown.map { $0.hash != mark.hash || $0.bytes != mark.bytes } ?? true
        self.shown = mark
        return (TimelineItem(id: id, at: at, kind: .assistantText(text: shown.text)), changed)
    }

    /// Keeps what fits under `maxRawBytes` (whole scalars); past it the stream is cut.
    /// Returns the bytes kept.
    private mutating func append(_ text: String) -> Int {
        guard !cut else { return 0 }
        let room = LiveTimeline.maxRawBytes - rawBytes
        var kept = text
        if text.utf8.count > room {
            kept = Self.prefix(of: text, bytes: room)
            cut = true
        }
        let storage = Self.address(of: raw)
        raw += kept
        // (Storage that moved took the text held so far with it.)
        if Self.address(of: raw) != storage { copiedBytes += rawBytes }
        rawBytes += kept.utf8.count
        return kept.utf8.count
    }

    /// Where the text's bytes live now.
    private static func address(of text: String) -> UnsafeRawPointer? {
        text.utf8.withContiguousStorageIfAvailable { UnsafeRawPointer($0.baseAddress) }.flatMap { $0 }
    }

    private static func prefix(of text: String, bytes limit: Int) -> String {
        var kept = String.UnicodeScalarView()
        var bytes = 0
        for scalar in text.unicodeScalars {
            bytes += String(scalar).utf8.count
            guard bytes <= limit else { break }
            kept.append(scalar)
        }
        return String(kept)
    }
}

extension ToolCall {
    /// The same call with another status; every other field is kept (a test checks each
    /// stored property).
    func with(status: Status) -> ToolCall {
        ToolCall(
            toolUseId: toolUseId, name: name, summary: summary, detail: detail, status: status, durationMs: durationMs,
            filePath: filePath, linesAdded: linesAdded, linesRemoved: linesRemoved, question: question,
            parentToolUseId: parentToolUseId, userModified: userModified, summaryIsWhole: summaryIsWhole, tokens: tokens)
    }

    /// The same call with `tokens` as its subagent's count; every other field is kept.
    func with(tokens: Int?) -> ToolCall {
        ToolCall(
            toolUseId: toolUseId, name: name, summary: summary, detail: detail, status: status, durationMs: durationMs,
            filePath: filePath, linesAdded: linesAdded, linesRemoved: linesRemoved, question: question,
            parentToolUseId: parentToolUseId, userModified: userModified, summaryIsWhole: summaryIsWhole, tokens: tokens)
    }
}

/// Values by id in insertion order, at most `capacity`: past it, the oldest is forgotten.
struct Recent<Value> {
    let capacity: Int
    private(set) var keys: [String] = []
    private var values: [String: Value] = [:]

    init(capacity: Int) {
        self.capacity = capacity
    }

    subscript(key: String) -> Value? { values[key] }

    /// Stores `value`; a new key goes last. Returns the entry forgotten to make room.
    @discardableResult
    mutating func set(_ key: String, _ value: Value) -> (String, Value)? {
        guard values.updateValue(value, forKey: key) == nil else { return nil }
        keys.append(key)
        guard keys.count > capacity else { return nil }
        let oldest = keys.removeFirst()
        return (oldest, values.removeValue(forKey: oldest)!)
    }

    /// Changes the value in place (no copy of what it holds); `nil` when there is none.
    mutating func update<Result>(_ key: String, _ body: (inout Value) -> Result) -> Result? {
        guard values[key] != nil else { return nil }
        return body(&values[key]!)
    }

    @discardableResult
    mutating func remove(_ key: String) -> Value? {
        guard let value = values.removeValue(forKey: key) else { return nil }
        keys.removeAll { $0 == key }
        return value
    }

    /// Every entry in insertion order; none is left.
    mutating func removeAll() -> [(String, Value)] {
        let all = keys.map { ($0, values[$0]!) }
        keys = []
        values = [:]
        return all
    }
}
