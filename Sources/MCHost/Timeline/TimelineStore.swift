import MCProtocol

/// One session's conversation items in transcript order, keyed by id.
///
/// An item whose id is already stored replaces it in place (a tool call that finished keeps
/// its position). Beyond `capacity` items, or `maxBytes` of encoded items (spec §8a.2: 32 MB
/// per session), the oldest items are dropped, except the newest plan, which the session
/// view always shows.
struct TimelineStore {
    /// The default byte budget: spec §8a.2's 32 MB per session's timeline.
    static let defaultMaxBytes = 32 * 1_024 * 1_024

    struct Entry {
        /// When the item was first stored: its position.
        let seq: Int
        /// When the item was last stored.
        var rev: Int
        var item: TimelineItem
        /// Its encoded size, for splitting messages.
        var bytes: Int
        /// Counts the updates that were not text added at the end (`TimelineItem.extends`).
        /// While it holds, a client that has the item's first `scalars` can be sent the rest
        /// as an append (`TimelineService`).
        var rewrites = 0
        /// The length of the item's text in Unicode scalars (0 for an item without text).
        var scalars: Int
    }

    let capacity: Int
    let maxBytes: Int
    /// The encoded size of every stored item.
    private(set) var totalBytes = 0
    private var entries: [String: Entry] = [:]
    /// Ids in position order from `head` on; the slots before `head` were dropped.
    private var order: [String] = []
    private var head = 0
    private var counter = 0
    private var planId: String?
    /// The last `seq` a seed stored (`markSeeded`): items up to it came from a transcript
    /// read, not from the live stream a client may have watched.
    private(set) var seededThrough = 0

    init(capacity: Int, maxBytes: Int = TimelineStore.defaultMaxBytes) {
        self.capacity = capacity
        self.maxBytes = maxBytes
    }

    var count: Int { entries.count }

    /// The id of the item stored last in position order.
    var newestId: String? { order.last }

    func entry(_ id: String) -> Entry? { entries[id] }

    /// Stores `item`, then drops the oldest items beyond capacity. Returns the ids dropped.
    @discardableResult
    mutating func apply(_ item: TimelineItem, bytes: Int) -> [String] {
        counter += 1
        let isPlan = if case .plan = item.kind { true } else { false }
        let scalars = item.kind.appendableText?.unicodeScalars.count ?? 0
        if var existing = entries[item.id] {
            if !item.extends(existing.item) { existing.rewrites += 1 }
            totalBytes += bytes - existing.bytes
            existing.rev = counter
            existing.item = item
            existing.bytes = bytes
            existing.scalars = scalars
            entries[item.id] = existing
            if isPlan, existing.seq > planSeq {
                planId = item.id
            } else if !isPlan, planId == item.id {
                planId = nil
            }
        } else {
            entries[item.id] = Entry(seq: counter, rev: counter, item: item, bytes: bytes, scalars: scalars)
            totalBytes += bytes
            order.append(item.id)
            if isPlan { planId = item.id }
        }
        return evict()
    }

    /// The position of the newest plan, 0 when there is none.
    private var planSeq: Int {
        guard let planId, let plan = entries[planId] else { return 0 }
        return plan.seq
    }

    private mutating func evict() -> [String] {
        var dropped: [String] = []
        while entries.count > capacity || (totalBytes > maxBytes && entries.count > 1) {
            // The plan moves up one slot instead of going; the item behind it goes.
            if order[head] == planId { order.swapAt(head, head + 1) }
            // Every id in `order` from `head` on is stored, as `all` relies on too.
            totalBytes -= entries.removeValue(forKey: order[head])!.bytes
            dropped.append(order[head])
            head += 1
        }
        if head > capacity {
            order.removeFirst(head)
            head = 0
        }
        return dropped
    }

    /// Every item in position order.
    var all: [Entry] {
        order[head...].map { entries[$0]! }
    }

    /// Everything stored so far came from a seed (a store just cleared and refilled from
    /// the transcript, `TimelineService.ingest(reset:)`).
    mutating func markSeeded() {
        seededThrough = counter
    }

    /// The items stored or replaced after `id` was first stored, in position order; `nil`
    /// when `id` is not stored (never was, or was dropped), or when a seed stored it.
    ///
    /// A seed stores each item once, so its entries say nothing about what changed since a
    /// client took its cursor: the client may hold that item, or one before it, cut off
    /// mid-stream from before the seed (a host restart, a relaunch, a hand-off). Such a
    /// cursor gets everything again with `reset` (Z3 I-2).
    func changes(after id: String) -> [Entry]? {
        guard let anchor = entries[id], anchor.seq > seededThrough else { return nil }
        return all.filter { $0.rev > anchor.seq }
    }
}

extension TimelineItem {
    /// True when this item is `earlier` with text added at the end and nothing else changed:
    /// a client that holds `earlier` can be sent just the new text (`timelineAppend`).
    func extends(_ earlier: TimelineItem) -> Bool {
        guard at == earlier.at, let text = kind.appendableText, let before = earlier.kind.appendableText,
              kind.withAppendableText(before) == earlier.kind
        else { return false }
        return text.unicodeScalars.starts(with: before.unicodeScalars)
    }
}

extension TimelineItem.Kind {
    /// The text an append may add to: a message's or a notice's.
    var appendableText: String? {
        switch self {
        case .userMessage(let text), .assistantText(let text), .notice(let text): text
        case .toolCall, .plan, .unknown: nil
        }
    }

    /// The same kind with `text` instead; nil for a kind without text.
    func withAppendableText(_ text: String) -> TimelineItem.Kind? {
        switch self {
        case .userMessage: .userMessage(text: text)
        case .assistantText: .assistantText(text: text)
        case .notice: .notice(text: text)
        case .toolCall, .plan, .unknown: nil
        }
    }
}
