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
/// - Echoes (`setEchoes`) are the client's own user rows, drawn before the host has the
///   message (spec §8a.1). The host's item with the same id takes the row over in place; an
///   echo is never the watch cursor, survives a reset the host did not send it in, and is
///   removed when the client no longer wants it (`rowIdentityChanges` counts those).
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
    }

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
    @ObservationIgnored public private(set) var lastBuiltRowIds: [String] = []
    /// Echo rows removed from the conversation (the host named the message its own way, or
    /// it was taken back): each moved the rows below it. The host's item replacing an echo
    /// in place counts nothing.
    @ObservationIgnored public private(set) var rowIdentityChanges = 0

    /// Every row held, oldest first. Sanitizes every row not drawn yet: views draw
    /// `visibleRows`.
    public var rows: [TimelineRow] {
        access(keyPath: \.rows)
        return slots.map(row(for:))
    }

    public var rowCount: Int {
        access(keyPath: \.rows)
        return slots.count
    }

    /// Rows above the window, revealed by `showEarlier()`.
    public var hiddenCount: Int {
        rowCount - visibleRows.count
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
        /// The calls made under this one, oldest first.
        var children: [Call] = []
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
    /// Rows held that are echoes, not the host's items.
    @ObservationIgnored private var echoIds: Set<String> = []

    public init(sessionId: String) {
        self.sessionId = sessionId
    }

    // MARK: Inputs

    /// Replaces everything held (the first answer to a watch, or a rewritten transcript).
    /// Echoes the items do not name are kept, after them.
    public func replaceAll(_ items: [TimelineItem]) {
        let echoes = flatten().compactMap { piece -> Message? in
            guard case .message(let message) = piece, echoIds.contains(message.id) else { return nil }
            return message
        }
        echoIds = []
        slots = []
        locations = [:]
        anchors = [:]
        rowCache = [:]
        callCache = [:]
        others = []
        planId = nil
        trimmedOrder = []
        trimmed = []
        now = NowModel(plan: nil)
        lastId = nil
        windowSize = Limits.window
        merge(items, echoes: echoes)
    }

    /// Appends new items and replaces those already held, in order.
    public func merge(_ items: [TimelineItem]) {
        merge(items, echoes: [])
    }

    private func merge(_ items: [TimelineItem], echoes: [Message]) {
        var appended = 0
        for item in items where ingest(item) {
            appended += 1
        }
        for echo in echoes where isFree(echo.id) {
            place(.message(echo))
            echoIds.insert(echo.id)
        }
        trimIfNeeded()
        lastBatchCount = appended
        version += 1
        if state != .ended {
            state = .ready
        }
        publish()
    }

    /// Shows exactly `items` as echoes (user messages only): those not held yet go at the end,
    /// echoes no longer listed are removed. An id the host already sent is never an echo.
    public func setEchoes(_ items: [TimelineItem]) {
        let wanted = items.compactMap { item -> Message? in
            guard case .userMessage(let text) = item.kind else { return nil }
            return Message(id: item.id, at: item.at, isUser: true, text: TimelineText.bounded(text, Limits.userText))
        }
        let wantedIds = Set(wanted.map(\.id))
        let unwanted = echoIds.subtracting(wantedIds)
        let added = wanted.filter { isFree($0.id) }
        guard !unwanted.isEmpty || !added.isEmpty else { return }
        if !unwanted.isEmpty {
            echoIds.subtract(unwanted)
            rowIdentityChanges += unwanted.count
            rebuild(flatten().filter { !unwanted.contains($0.id) })
        }
        for echo in added {
            place(.message(echo))
            echoIds.insert(echo.id)
        }
        publish()
    }

    /// The row `id` is an echo the host has not confirmed.
    public func isLocal(_ id: String) -> Bool {
        echoIds.contains(id)
    }

    /// Grows the window by `Limits.window` rows, while any are hidden.
    public func showEarlier() {
        guard hiddenCount > 0 else { return }
        windowSize += Limits.window
        publish()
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

    /// True when the item became a new row.
    private func ingest(_ item: TimelineItem) -> Bool {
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
        }
        return ingestRow(piece)
    }

    private func ingestRow(_ piece: Piece) -> Bool {
        let id = piece.id
        guard !others.contains(id), !trimmed.contains(id) else { return false }
        guard locations[id] == nil else {
            if !patch(id, with: piece) {
                rebuild(flatten().map { $0.id == id ? piece : $0 })
            }
            // The host's own item for an echo: new from the host, so the cursor moves to it.
            if echoIds.remove(id) != nil {
                lastId = id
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
            locations[call.itemId] = .child(slot: anchor.slot, index: anchor.index, child: calls[anchor.index].children.count)
            calls[anchor.index].children.append(Call(itemId: call.itemId, call: call.call))
            callCache[calls[anchor.index].itemId] = nil
        }
        return anchor
    }

    /// No row, plan or unknown record holds `id`, and it was never trimmed away.
    private func isFree(_ id: String) -> Bool {
        locations[id] == nil && !others.contains(id) && !trimmed.contains(id)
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
            return updateStrip(at: slot) { $0[index] = Call(itemId: id, call: call.call, children: $0[index].children) }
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
        slots.flatMap { slot -> [Piece] in
            switch slot {
            case .message(let message): [.message(message)]
            case .notice(let notice): [.notice(notice)]
            case .tools(_, let calls):
                calls.flatMap { call in
                    [.tool(Call(itemId: call.itemId, call: call.call))] + call.children.map(Piece.tool)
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
        let gone = pieces.prefix(overflow).map(\.id)
        remember(trimmed: gone)
        echoIds.subtract(gone)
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

    private func publish() {
        withMutation(keyPath: \.rows) {}
        lastBuiltRowIds = []
        visibleRows = slots.suffix(windowSize).map(row(for:))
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
        let row = ToolCallRow(call.call, children: call.children.map(callRow))
        callCache[call.itemId] = row
        return row
    }
}

extension ToolCall {
    static let stoppedDetail = "Stopped: the session ended before it finished"

    /// The call as an ended session shows it, when it never got its result: failed.
    func stopped() -> ToolCall {
        ToolCall(
            toolUseId: toolUseId, name: name, summary: summary, detail: Self.stoppedDetail, status: .failed,
            durationMs: durationMs, filePath: filePath, linesAdded: linesAdded, linesRemoved: linesRemoved,
            parentToolUseId: parentToolUseId, userModified: userModified)
    }
}
