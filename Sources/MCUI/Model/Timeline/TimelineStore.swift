import Foundation
import MCProtocol
import Observation

/// One session's conversation, as rows ready to draw. Items arrive from the host in
/// batches (`replaceAll` for a reset, `merge` otherwise). The row layout is kept
/// incrementally (an append costs O(1), a replacement patches one row), and rows are
/// sanitized only when drawn: the tail window, cached per row until it changes. So a batch
/// costs O(batch) plus the window, never O(everything held).
///
/// Rules:
/// - Consecutive tool calls share one `.tools` strip whose id is its first call's item id.
/// - A call whose `parentToolUseId` names a call held (a subagent's work under its Task
///   call) joins that call's children, one level deep: a grandchild joins the top-level
///   call. Only that call's row changes. A call whose parent is unknown is drawn as usual.
/// - A `.notice` is a row of its own (it ends a tool strip).
/// - `.plan` items are not rows: the newest one drives `now`. `.unknown` items are skipped.
/// - A later item with an id already held replaces it in place. An id keeps the category
///   it first arrived with (a row, a plan, or an unknown record); a later item that would
///   move it to another category is ignored. Only the newest plan's id updates `now`.
/// - At most `Limits.items` items are held: past that the oldest rows go (down to
///   `Limits.trimmedItems`, so trimming runs once per hundreds of appends), the plan stays.
///   A late replacement of a row trimmed away is ignored: it never comes back at the bottom
///   (review R2 M-2).
/// - `lastId`, the watch cursor, is never a plan: plan ids are fixed (`plan`), so after a
///   `/clear` the new conversation's plan would match it and skip the reset (R2 M-1).
/// - An ended conversation shows its still-running calls as stopped (R2 M-6).
/// - Echoes (`TimelineStore+Echoes`) are the client's own user rows, drawn below the
///   host's rows until the host's item with the same id arrives; that item then takes its
///   place in the host's order like any new item.
/// - A call keeps fewer than `Limits.childrenPerCall` calls under it. At the limit the
///   oldest finished ones go (running ones only when there are not enough finished). They
///   are counted (`ToolCallRow.hiddenChildren`, `hiddenFailed`) and forgotten like trimmed
///   rows, so one busy subagent cannot make its row grow without bound.
/// - Memory (spec §8a.2): `keepLastWindow` sets aside all but the last window of an idle
///   session, and `shrink(toBytes:)` sets aside the oldest rows of a conversation over its
///   byte budget. "Show earlier" on rows set aside asks for the conversation again
///   (`onReloadEarlier`).
@MainActor
@Observable
public final class TimelineStore {
    public enum Limits {
        /// Rows drawn at first, and how many more each "Show earlier" adds.
        public static let window = 200
        public static let items = 5_000
        public static let trimmedItems = 4_500
        /// Characters kept of a user message (sanitized) and of assistant Markdown source.
        public static let userText = 16_384
        public static let assistantText = 65_536
        public static let stateMessage = 160
        /// Characters of a notice's line, sanitized.
        public static let noticeText = 200
        /// Calls kept under one call (a subagent's work). At this many, the oldest
        /// `childrenTrimmed` go and are only counted.
        public static let childrenPerCall = 250
        public static let childrenTrimmed = 50
        /// Subagent calls remembered for the Agents view; past this the oldest is forgotten.
        public static let agentCalls = 64
        /// User messages remembered as sent by someone else (`authors`): as many as the items
        /// kept, so a row never loses its author while it is held.
        public static let authorMarks = items
    }

    /// The user messages someone other than the user sent (`TimelineItem.author`), by item id:
    /// the Supervisor under a grant. Their bubbles say so.
    public private(set) var authors: [String: MessageAuthor] = [:]
    private var authorOrder: [String] = []

    public let sessionId: String
    /// The tail window of the rows: what the conversation list draws.
    public private(set) var visibleRows: [TimelineRow] = []
    /// The newest plan's progress (empty while there is none).
    public private(set) var now = NowModel(plan: nil)
    /// The newest item id received: the `after` cursor for the next watch.
    public private(set) var lastId: String?
    public internal(set) var state: TimelineLoadState = .idle
    /// Bumped once per applied batch.
    public private(set) var version = 0
    /// New items that became rows in the last batch (replacements not counted).
    public private(set) var lastBatchCount = 0
    public private(set) var windowSize = Limits.window
    /// Whether the conversation list sticks to the newest row, and what arrived unseen.
    public internal(set) var follower = TailFollower()
    /// The tool strips the user opened (true) or folded (false), by strip id. Kept for the
    /// life of the store (this session, while the app runs), across resets.
    public private(set) var stripOverrides: [String: Bool] = [:]
    /// The ids of the rows built anew (not taken from the cache) since the last update
    /// began: spec §8a.2's "one delta invalidates exactly one row", observable in tests.
    @ObservationIgnored public internal(set) var lastBuiltRowIds: [String] = []
    /// Echo rows, oldest first, drawn after the held rows (`TimelineStore+Echoes`).
    @ObservationIgnored var echoes: [EchoRow] = []
    /// The host's text of the items that may still grow, for `timelineAppend` (fed before
    /// the frame coalescer, `AppModel.applyTimeline`).
    @ObservationIgnored var appends = TimelineAppends()
    /// Echoes removed without the host's item of their id: each moved the rows below it.
    /// An echo the host's item takes over counts nothing.
    @ObservationIgnored public internal(set) var rowIdentityChanges = 0

    /// Every row held, oldest first. Sanitizes every row not drawn yet: views draw
    /// `visibleRows`.
    public var rows: [TimelineRow] {
        access(keyPath: \.rows)
        return slots.map(row(for:)) + echoes.map(\.row)
    }

    /// The rows held, echoes included.
    public var rowCount: Int {
        access(keyPath: \.rows)
        return slots.count + echoes.count
    }

    /// Rows above the window, revealed by `showEarlier()`: those held, and those set aside
    /// while the session was idle.
    public var hiddenCount: Int {
        rowCount - visibleRows.count + setAsideCount
    }

    /// Rows `keepLastWindow` and `shrink(toBytes:)` set aside: the host still has them.
    public private(set) var setAsideCount = 0
    /// Asks for the whole conversation again, to show rows set aside (set by the model).
    /// False when it could not be asked for (no connection): nothing is expected then.
    @ObservationIgnored var onReloadEarlier: (() -> Bool)?
    /// The window the conversation asked for again opens with.
    @ObservationIgnored private var reloadWindow: Int?

    /// "Show earlier" asked for the conversation again and the answer has not come.
    var isReloadingEarlier: Bool { reloadWindow != nil }

    /// What the rows held cost in memory, as `TimelineMemory` counts it. Walks every row.
    var footprint: Int {
        slots.reduce(0) { $0 + bytes(of: $1) }
    }

    private struct Message {
        let id: String
        let at: Date
        let isUser: Bool
        /// Bounded, not yet sanitized.
        let text: String
    }

    private struct Call {
        let itemId: String
        let call: ToolCall
        /// The calls made under this one, oldest first, fewer than `Limits.childrenPerCall`.
        var children: [Call] = []
        /// Older calls made under this one: counted, no longer kept.
        var hiddenChildren = 0
        /// How many of those had failed.
        var hiddenFailed = 0
    }

    private struct Notice {
        let id: String
        let at: Date
        /// Bounded, not yet sanitized.
        let text: String
    }

    private enum Piece {
        case message(Message)
        case tool(Call)
        case notice(Notice)

        var id: String {
            switch self {
            case .message(let message): message.id
            case .tool(let call): call.itemId
            case .notice(let notice): notice.id
            }
        }
    }

    private enum Slot {
        case message(Message)
        case tools(id: String, calls: [Call])
        case notice(Notice)
    }

    /// A top-level call: its strip's slot and its index in the strip.
    private struct Anchor {
        let slot: Int
        let index: Int
    }

    private enum Location {
        /// A message or a notice.
        case row(slot: Int)
        case call(slot: Int, index: Int)
        /// One of the children of the call at `slot`, `index`.
        case child(slot: Int, index: Int, child: Int)
    }

    @ObservationIgnored private var slots: [Slot] = []
    @ObservationIgnored private var locations: [String: Location] = [:]
    /// Where each call held sits, by `toolUseId` (for a nested call, its top-level call):
    /// where a nested call finds its parent.
    @ObservationIgnored private var anchors: [String: Anchor] = [:]
    /// Sanitized rows by row id, and tool calls by item id, until they change.
    @ObservationIgnored private var rowCache: [String: TimelineRow] = [:]
    @ObservationIgnored private var callCache: [String: ToolCallRow] = [:]
    /// Ids of plans and unknown records seen.
    @ObservationIgnored private var others: Set<String> = []
    @ObservationIgnored private var planId: String?
    /// Ids of rows trimmed away, newest last, at most `Limits.items`.
    @ObservationIgnored private var trimmedOrder: [String] = []
    @ObservationIgnored private var trimmed: Set<String> = []
    /// The top-level subagent calls seen (`subagentTools`), oldest first, with the time of
    /// each one's first item: at most `Limits.agentCalls`.
    @ObservationIgnored private var agentStarts: [(id: String, at: Date)] = []

    public init(sessionId: String) {
        self.sessionId = sessionId
    }

    // MARK: Inputs

    /// Replaces everything held (the first answer to a watch, or a rewritten transcript).
    public func replaceAll(_ items: [TimelineItem]) {
        slots = []
        locations = [:]
        anchors = [:]
        rowCache = [:]
        callCache = [:]
        others = []
        planId = nil
        trimmedOrder = []
        trimmed = []
        agentStarts = []
        now = NowModel(plan: nil)
        lastId = nil
        windowSize = reloadWindow ?? Limits.window
        reloadWindow = nil
        setAsideCount = 0
        merge(items)
    }

    /// Appends new items and replaces those already held, in order.
    public func merge(_ items: [TimelineItem]) {
        var appended = 0
        for item in items where ingest(item) {
            appended += 1
        }
        trimIfNeeded()
        lastBatchCount = appended
        version += 1
        if state != .ended {
            state = .ready
        }
        publish()
    }

    /// Grows the window by `Limits.window` rows, while any are hidden. When the rows
    /// above were set aside, asks for the conversation again; it then opens that much wider.
    public func showEarlier() {
        guard hiddenCount > 0 else { return }
        guard rowCount > visibleRows.count else {
            if onReloadEarlier?() == true {
                reloadWindow = windowSize + Limits.window
            }
            return
        }
        windowSize += Limits.window
        publish()
    }

    // MARK: Memory

    /// Sets aside all but the last `Limits.window` rows (an idle session, spec §8a.2). The
    /// watch cursor stays, so a later watch asks only for what came after.
    func keepLastWindow() {
        guard slots.count > Limits.window else { return }
        windowSize = Limits.window
        setAsideCount += dropOldestRows(keeping: Limits.window)
    }

    /// What `shrink(toBytes:)` shrinks to, as a share of the budget: below it, so a
    /// conversation at its budget is not shrunk again by every row that arrives.
    static let shrinkTarget = 0.9

    /// Sets aside the oldest rows of a conversation over `budget` bytes, until it is at
    /// `shrinkTarget` of the budget. The rows of the open window (at least `Limits.window`)
    /// always stay: nothing the user paged to is taken away.
    func shrink(toBytes budget: Int) {
        let held = footprint
        guard held > budget else { return }
        var excess = held - Int(Double(budget) * Self.shrinkTarget)
        var extra = 0
        while excess > 0, extra < slots.count - windowSize {
            excess -= bytes(of: slots[extra])
            extra += 1
        }
        setAsideCount += dropOldestRows(keeping: slots.count - extra)
    }

    /// Drops the oldest rows so that `count` stay, and returns how many went. Their items
    /// are remembered as trimmed: a late replacement never comes back at the bottom.
    private func dropOldestRows(keeping count: Int) -> Int {
        let extra = slots.count - count
        guard extra > 0 else { return 0 }
        remember(trimmed: flatten(slots.prefix(extra)).map(\.id))
        rebuild(flatten(slots.dropFirst(extra)))
        publish()
        return extra
    }

    private func bytes(of slot: Slot) -> Int {
        switch slot {
        case .message(let message):
            TimelineMemory.messageBytes(message.text, isUser: message.isUser)
        case .notice(let notice):
            TimelineMemory.messageBytes(notice.text, isUser: false)
        case .tools(_, let calls):
            calls.reduce(TimelineMemory.rowOverhead) { total, call in
                call.children.reduce(total + TimelineMemory.callBytes(call.call)) { $0 + TimelineMemory.callBytes($1.call) }
            }
        }
    }

    /// Which strips are open, given the setting's default.
    public func expansion(expandsByDefault: Bool) -> StripExpansion {
        StripExpansion(expandsByDefault: expandsByDefault, overrides: stripOverrides)
    }

    /// Opens or folds one strip.
    public func toggleStrip(_ stripId: String, expandsByDefault: Bool) {
        stripOverrides = expansion(expandsByDefault: expandsByDefault).toggling(stripId).overrides
    }

    func markUnavailable(_ message: String) {
        state = .unavailable(CardText.plain(message, maxLength: Limits.stateMessage))
    }

    /// The session ended: no call of it is running any more.
    func markEnded() {
        state = .ended
        let stopped = flatten().compactMap { piece -> Piece? in
            guard case .tool(let call) = piece, call.call.status == .running else { return nil }
            return .tool(Call(itemId: call.itemId, call: call.call.stopped()))
        }
        guard !stopped.isEmpty else { return }
        stopped.forEach { _ = patch($0.id, with: $0) }
        publish()
    }

    // MARK: Ingest

    /// True when the item became a new row. The host's item for an echo takes the echo's
    /// place among the rows but is no new row: it was drawn already.
    private func ingest(_ item: TimelineItem) -> Bool {
        let wasEcho = dropEcho(item.id)
        return ingestHostItem(item) && !wasEcho
    }

    private func ingestHostItem(_ item: TimelineItem) -> Bool {
        let piece: Piece
        switch item.kind {
        case .plan(let steps):
            ingestOther(item.id, plan: steps)
            return false
        case .notice(let text):
            piece = .notice(Notice(id: item.id, at: item.at, text: TimelineText.bounded(text, Limits.noticeText)))
        case .unknown:
            ingestOther(item.id, plan: nil)
            return false
        case .userMessage(let text):
            noteAuthor(of: item)
            piece = .message(Message(
                id: item.id, at: item.at, isUser: true,
                text: TimelineText.bounded(text, Limits.userText)
            ))
        case .assistantText(let text):
            piece = .message(Message(
                id: item.id, at: item.at, isUser: false,
                text: TimelineText.bounded(text, Limits.assistantText)
            ))
        case .toolCall(let call):
            piece = .tool(Call(itemId: item.id, call: call))
            noteAgentStart(item, call)
        }
        return ingestRow(piece)
    }

    /// Remembers who sent a user message the user did not; at most `Limits.authorMarks`.
    private func noteAuthor(of item: TimelineItem) {
        guard let author = item.author, authors.updateValue(author, forKey: item.id) == nil else { return }
        authorOrder.append(item.id)
        if authorOrder.count > Limits.authorMarks { authors[authorOrder.removeFirst()] = nil }
    }

    private func ingestRow(_ piece: Piece) -> Bool {
        let id = piece.id
        guard !others.contains(id), !trimmed.contains(id) else { return false }
        guard locations[id] == nil else {
            if !patch(id, with: piece) {
                rebuild(flatten().map { $0.id == id ? piece : $0 })
            }
            return false
        }
        place(piece)
        lastId = id
        return true
    }

    /// A plan (`plan` non-nil) or an unknown record.
    private func ingestOther(_ id: String, plan: [PlanStep]?) {
        guard locations[id] == nil else { return }
        if others.insert(id).inserted {
            guard plan != nil else {
                lastId = id
                return
            }
            planId = id
        }
        if let plan, planId == id {
            now = NowModel(plan: plan)
        }
    }

    // MARK: Layout

    /// Appends a row, joins the tool strip at the end, or joins the children of its parent.
    private func place(_ piece: Piece) {
        switch piece {
        case .message(let message):
            locations[message.id] = .row(slot: slots.count)
            slots.append(.message(message))
        case .notice(let notice):
            locations[notice.id] = .row(slot: slots.count)
            slots.append(.notice(notice))
        case .tool(let call):
            if let anchor = nest(call) {
                anchors[call.call.toolUseId] = anchor
                return
            }
            // A question stands alone: it is drawn as the exchange, not as a capsule.
            let last = call.call.question == nil && !endsWithQuestion ? slots.indices.last : nil
            let joined = last.map { last in
                updateStrip(at: last) { calls in
                    locations[call.itemId] = .call(slot: last, index: calls.count)
                    anchors[call.call.toolUseId] = Anchor(slot: last, index: calls.count)
                    calls.append(call)
                }
            } ?? false
            if !joined {
                locations[call.itemId] = .call(slot: slots.count, index: 0)
                // A question is drawn as the exchange: nothing nests under it.
                if call.call.question == nil {
                    anchors[call.call.toolUseId] = Anchor(slot: slots.count, index: 0)
                }
                slots.append(.tools(id: call.itemId, calls: [call]))
            }
        }
    }

    /// Adds `call` to the children of the top-level call its parent is (or is under), and
    /// returns where that call is; nil when its parent is not held, or it is a question
    /// (drawn as the exchange, never nested).
    private func nest(_ call: Call) -> Anchor? {
        guard call.call.question == nil, let parent = call.call.parentToolUseId,
              let anchor = anchors[parent] else { return nil }
        _ = updateStrip(at: anchor.slot) { calls in
            callCache[calls[anchor.index].itemId] = nil
            locations[call.itemId] = .child(slot: anchor.slot, index: anchor.index, child: calls[anchor.index].children.count)
            calls[anchor.index].children.append(Call(itemId: call.itemId, call: call.call))
            if calls[anchor.index].children.count >= Limits.childrenPerCall {
                dropOldestChildren(of: &calls[anchor.index], at: anchor)
            }
        }
        return anchor
    }

    /// A row, plan or unknown record holds `id`, or held it before it was trimmed away.
    func holds(_ id: String) -> Bool {
        locations[id] != nil || others.contains(id) || trimmed.contains(id)
    }

    /// Forgets `Limits.childrenTrimmed` calls under `parent` (counted from now on) and
    /// gives the ones that stay their new places. The oldest finished calls go first: a
    /// call still running would never get its result. Running ones go only when there are
    /// not enough finished ones, oldest first.
    private func dropOldestChildren(of parent: inout Call, at anchor: Anchor) {
        let finished = parent.children.indices.filter { parent.children[$0].call.status != .running }
        let running = parent.children.indices.filter { parent.children[$0].call.status == .running }
        let gone = Set((finished + running).prefix(Limits.childrenTrimmed))
        var kept: [Call] = []
        for (index, child) in parent.children.enumerated() {
            guard gone.contains(index) else {
                locations[child.itemId] = .child(slot: anchor.slot, index: anchor.index, child: kept.count)
                kept.append(child)
                continue
            }
            remember(trimmed: [child.itemId])
            locations[child.itemId] = nil
            callCache[child.itemId] = nil
            parent.hiddenFailed += child.call.status == .failed ? 1 : 0
        }
        parent.hiddenChildren += gone.count
        parent.children = kept
    }

    /// The last row is a question's own strip.
    private var endsWithQuestion: Bool {
        guard case .tools(_, let calls)? = slots.last else { return false }
        return calls.contains { $0.call.question != nil }
    }

    /// Replaces a held item in place; false when its row shape changed.
    private func patch(_ id: String, with piece: Piece) -> Bool {
        switch (locations[id], piece) {
        case (.row(let slot)?, .message(let message)):
            guard case .message = slots[slot] else { return false }
            slots[slot] = .message(message)
            rowCache[id] = nil
            return true
        case (.row(let slot)?, .notice(let notice)):
            guard case .notice = slots[slot] else { return false }
            slots[slot] = .notice(notice)
            rowCache[id] = nil
            return true
        case (.call(let slot, let index)?, .tool(let call)):
            callCache[id] = nil
            return updateStrip(at: slot) {
                $0[index] = Call(
                    itemId: id, call: call.call, children: $0[index].children, hiddenChildren: $0[index].hiddenChildren,
                    hiddenFailed: $0[index].hiddenFailed)
            }
        case (.child(let slot, let index, let child)?, .tool(let call)):
            callCache[id] = nil
            return updateStrip(at: slot) { calls in
                calls[index].children[child] = Call(itemId: id, call: call.call)
                callCache[calls[index].itemId] = nil
            }
        default:
            return false
        }
    }

    /// Runs `body` on the calls of the tool strip at `slot`; false when that slot is no strip.
    private func updateStrip(at slot: Int, _ body: (inout [Call]) -> Void) -> Bool {
        guard case .tools(let stripId, var calls) = slots[slot] else { return false }
        // Drop the slot's reference first so the calls are changed in place.
        slots[slot] = .tools(id: stripId, calls: [])
        body(&calls)
        slots[slot] = .tools(id: stripId, calls: calls)
        rowCache[stripId] = nil
        return true
    }

    /// Every row item held, oldest first: a call, then the calls made under it.
    private func flatten() -> [Piece] {
        flatten(slots)
    }

    /// The row items of `slots`, oldest first. A call keeps its count of calls not kept.
    private func flatten(_ slots: some Sequence<Slot>) -> [Piece] {
        slots.flatMap { slot -> [Piece] in
            switch slot {
            case .message(let message): [.message(message)]
            case .notice(let notice): [.notice(notice)]
            case .tools(_, let calls):
                calls.flatMap { call in
                    [.tool(Call(
                        itemId: call.itemId, call: call.call, hiddenChildren: call.hiddenChildren,
                        hiddenFailed: call.hiddenFailed))]
                        + call.children.map(Piece.tool)
                }
            }
        }
    }

    private func rebuild(_ pieces: [Piece]) {
        slots = []
        locations = [:]
        anchors = [:]
        rowCache = [:]
        callCache = [:]
        pieces.forEach(place)
    }

    /// Past the cap: forget the unknown records and older plans, then the oldest rows.
    private func trimIfNeeded() {
        let rowItems = locations.count
        guard rowItems + others.count > Limits.items else { return }
        others = planId.map { [$0] } ?? []
        let overflow = rowItems - Limits.trimmedItems
        guard overflow > 0 else { return }
        let pieces = flatten()
        remember(trimmed: pieces.prefix(overflow).map(\.id))
        rebuild(Array(pieces.dropFirst(overflow)))
    }

    private func remember(trimmed ids: [String]) {
        trimmedOrder += ids
        if trimmedOrder.count > Limits.items {
            trimmedOrder.removeFirst(trimmedOrder.count - Limits.items)
            trimmed = Set(trimmedOrder)
        } else {
            trimmed.formUnion(ids)
        }
    }

    // MARK: Rows

    func publish() {
        withMutation(keyPath: \.rows) {}
        lastBuiltRowIds = []
        visibleRows = slots.suffix(windowSize).map(row(for:)) + echoes.map(\.row)
    }

    private func row(for slot: Slot) -> TimelineRow {
        switch slot {
        case .message(let message):
            if let cached = rowCache[message.id] {
                return cached
            }
            let row: TimelineRow = message.isUser
                ? .user(id: message.id, at: message.at, text: TimelineText.user(message.text))
                : .assistant(id: message.id, at: message.at, text: TimelineText.assistant(message.text))
            return built(row)
        case .notice(let notice):
            if let cached = rowCache[notice.id] {
                return cached
            }
            return built(.notice(id: notice.id, at: notice.at, text: CardText.plain(notice.text, maxLength: Limits.noticeText)))
        case .tools(let id, let calls):
            if let cached = rowCache[id] {
                return cached
            }
            return built(.tools(id: id, calls: calls.map(callRow)))
        }
    }

    /// Caches a row just built, and notes that it was built.
    private func built(_ row: TimelineRow) -> TimelineRow {
        rowCache[row.id] = row
        lastBuiltRowIds.append(row.id)
        return row
    }

    private func callRow(_ call: Call) -> ToolCallRow {
        if let cached = callCache[call.itemId] {
            return cached
        }
        let row = ToolCallRow(
            call.call, children: call.children.map(callRow), hiddenChildren: call.hiddenChildren,
            hiddenFailed: call.hiddenFailed)
        callCache[call.itemId] = row
        return row
    }
}

/// A subagent's call as the Agents view lists it (`TimelineStore.agentCalls`).
public struct AgentCall: Equatable, Sendable {
    /// The call's item id.
    public let itemId: String
    /// The tool strip that draws it (the conversation row to scroll to).
    public let stripId: String
    /// When it started: the time of the call's first item (`TimelineItem.at`, the host's);
    /// later updates of the call do not change it.
    public let at: Date
    /// The call, sanitized, with the calls made under it.
    public let call: ToolCallRow
}

// MARK: Subagents

extension TimelineStore {
    /// The tools that start a subagent: Claude's `Task` (`Agent` in newer versions) and the
    /// name the host gives Codex's subagent calls.
    static let subagentTools: Set<String> = ["Task", "Agent"]

    /// The subagent calls still held, oldest first: top-level calls of `subagentTools`, at
    /// most `Limits.agentCalls`. A call trimmed away is no longer listed.
    public var agentCalls: [AgentCall] {
        access(keyPath: \.rows)
        return agentStarts.compactMap { entry in
            guard case .call(let slot, let index)? = locations[entry.id],
                  case .tools(let stripId, let calls) = slots[slot] else { return nil }
            return AgentCall(itemId: entry.id, stripId: stripId, at: entry.at, call: callRow(calls[index]))
        }
    }

    /// How many of `agentCalls` run now, without building their rows.
    public var runningAgentCalls: Int {
        access(keyPath: \.rows)
        return agentStarts.reduce(0) { count, entry in
            guard case .call(let slot, let index)? = locations[entry.id],
                  case .tools(_, let calls) = slots[slot], calls[index].call.status == .running else { return count }
            return count + 1
        }
    }

    /// Remembers when a top-level subagent call started, once per call.
    fileprivate func noteAgentStart(_ item: TimelineItem, _ call: ToolCall) {
        guard call.parentToolUseId == nil, call.question == nil, Self.subagentTools.contains(call.name),
              !agentStarts.contains(where: { $0.id == item.id }) else { return }
        agentStarts.append((item.id, item.at))
        if agentStarts.count > Limits.agentCalls {
            agentStarts.removeFirst(agentStarts.count - Limits.agentCalls)
        }
    }
}

extension ToolCall {
    static let stoppedDetail = "Stopped: the session ended before it finished"

    /// The call as an ended session shows it, when it never got its result: failed.
    func stopped() -> ToolCall {
        ToolCall(
            toolUseId: toolUseId, name: name, summary: summary, detail: Self.stoppedDetail, status: .failed,
            durationMs: durationMs, filePath: filePath, linesAdded: linesAdded, linesRemoved: linesRemoved,
            parentToolUseId: parentToolUseId, userModified: userModified, summaryIsWhole: summaryIsWhole, tokens: tokens)
    }
}
