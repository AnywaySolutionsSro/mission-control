import MCProtocol

/// One session's conversation items in transcript order, keyed by id.
///
/// An item whose id is already stored replaces it in place (a tool call that finished keeps
/// its position). Beyond `capacity` the oldest items are dropped, except the newest plan,
/// which the session view always shows.
struct TimelineStore {
    struct Entry {
        /// When the item was first stored: its position.
        let seq: Int
        /// When the item was last stored.
        var rev: Int
        var item: TimelineItem
        /// Its encoded size, for splitting messages.
        var bytes: Int
    }

    let capacity: Int
    private var entries: [String: Entry] = [:]
    /// Ids in position order from `head` on; the slots before `head` were dropped.
    private var order: [String] = []
    private var head = 0
    private var counter = 0
    private var planId: String?

    init(capacity: Int) {
        self.capacity = capacity
    }

    var count: Int { entries.count }

    func entry(_ id: String) -> Entry? { entries[id] }

    /// Stores `item`, then drops the oldest items beyond capacity.
    mutating func apply(_ item: TimelineItem, bytes: Int) {
        counter += 1
        let isPlan = if case .plan = item.kind { true } else { false }
        if var existing = entries[item.id] {
            existing.rev = counter
            existing.item = item
            existing.bytes = bytes
            entries[item.id] = existing
            if isPlan, existing.seq > planSeq {
                planId = item.id
            } else if !isPlan, planId == item.id {
                planId = nil
            }
        } else {
            entries[item.id] = Entry(seq: counter, rev: counter, item: item, bytes: bytes)
            order.append(item.id)
            if isPlan { planId = item.id }
        }
        evict()
    }

    /// The position of the newest plan, 0 when there is none.
    private var planSeq: Int {
        guard let planId, let plan = entries[planId] else { return 0 }
        return plan.seq
    }

    private mutating func evict() {
        while entries.count > capacity {
            // The plan moves up one slot instead of going; the item behind it goes.
            if order[head] == planId { order.swapAt(head, head + 1) }
            entries[order[head]] = nil
            head += 1
        }
        if head > capacity {
            order.removeFirst(head)
            head = 0
        }
    }

    /// Every item in position order.
    var all: [Entry] {
        order[head...].map { entries[$0]! }
    }

    /// The items stored or replaced after `id` was first stored, in position order; `nil`
    /// when `id` is not stored (never was, or was dropped).
    func changes(after id: String) -> [Entry]? {
        guard let anchor = entries[id] else { return nil }
        return all.filter { $0.rev > anchor.seq }
    }
}
