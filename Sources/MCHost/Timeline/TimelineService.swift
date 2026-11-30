import Foundation
import MCProtocol

/// One connected client as the timeline sees it: an id, and a way to hand it a message.
/// `deliver` returns false when the client cannot take more (it fell behind or is gone);
/// the client then loses every watch.
public struct TimelineClient: Sendable {
    /// How the service paces its pushes to this client (`Watcher.refreshPace`).
    public enum Pacing: Sendable {
        /// Every `Settings.pushInterval`: a client on this Mac, and tests.
        case fixed
        /// From `DeltaPacer.fastest` to `DeltaPacer.slowest` by what waits in its outbox
        /// (spec §8a.7): a client that reads appends.
        case adaptive
        /// At most every `DeltaPacer.slowest`: an older client, which is sent a growing
        /// message whole each time.
        case slow
    }

    public let id: UUID
    let deliver: @Sendable (ServerMessage) -> Bool
    /// How many messages the client takes right now. A client that cannot say takes any number.
    let room: @Sendable () -> Int
    /// How many lines wait in the client's outbox now (`adaptive` pacing reads it).
    let backlog: @Sendable () -> Int
    let pacing: Pacing
    /// The client reads `ServerMessage.timelineAppend` (`ClientFeature.timelineAppend`).
    let appends: Bool

    public init(
        id: UUID = UUID(), room: @escaping @Sendable () -> Int = { .max },
        backlog: @escaping @Sendable () -> Int = { 0 }, pacing: Pacing = .fixed, appends: Bool = false,
        deliver: @escaping @Sendable (ServerMessage) -> Bool
    ) {
        self.id = id
        self.room = room
        self.backlog = backlog
        self.pacing = pacing
        self.appends = appends
        self.deliver = deliver
    }
}

/// Serves each session's conversation, and the clients watching it. A session's items come
/// from the engine: its driver's live events (`ingest`) and the history before them
/// (`seed`). Nothing here reads a transcript. Each session has a bounded item store, kept
/// when the last watcher leaves.
///
/// Pushes are batched and paced per watcher: apart from the answer to its watch, a watcher
/// gets at most one push per `pushInterval` and session (with `interval` at least as
/// long). The tick pushes what is pending every `interval`; `ingest` pushes at once only to
/// a watcher that got nothing within `pushInterval`, and a tick within `pushInterval` of
/// that push skips it. A push is up to `maxBytesPerTick` in messages of at most
/// `maxItemsPerMessage` items and `maxMessageBytes` of encoded items (one item of up to
/// `maxItemBytes` alone), and no more messages than the client has room for. The answer to
/// a watch (and a reset) is paced the same way: its first message goes at once, the rest
/// follows in later pushes within the same byte budget and the client's room, so a large
/// store never floods a client's buffer (review R2 M-4).
public actor TimelineService {
    public struct Settings: Sendable {
        /// How often pending items are pushed to a watched session's watchers.
        public var interval: Duration = .milliseconds(100)
        /// The least time between two messages to one watcher (spec §8a: 50 ms).
        public var pushInterval: Duration = .milliseconds(50)
        /// Items kept per session (the oldest go first, the newest plan stays).
        public var maxItems = 5_000
        public var maxItemsPerMessage = 256
        /// Encoded items per message. Small on purpose: a message is one line, and a line that
        /// has started cannot be overtaken by an approval (`OutboundScheduler`). An item
        /// larger than this travels alone.
        public var maxMessageBytes = 32 * 1_024
        /// Encoded items per watcher and push, in as many messages as that takes: what one
        /// message carried when messages were large, so history is not slower for being cut
        /// small. A client that has no room (`TimelineClient.room`) gets less.
        public var maxBytesPerTick = 256 * 1_024
        /// The largest single item kept; a larger one is dropped. It holds a message at
        /// `LiveTimeline.maxTextBytes` even when every character encodes as two bytes, and is
        /// well within the line cap.
        public var maxItemBytes = 768 * 1_024
        /// Encoded items kept per session (spec §8a.2: 32 MB in the host per session's
        /// timeline); the oldest go first, as for `maxItems`.
        public var maxSessionBytes = TimelineStore.defaultMaxBytes

        public init() {}
    }

    let settings: Settings
    private let sleep: @Sendable (Duration) async throws -> Void
    private let now: @Sendable () -> ContinuousClock.Instant
    private let log: @Sendable (String) -> Void
    private var sessions: [String: SessionTimeline] = [:]

    /// - Parameters:
    ///   - sleep: waits between pushes; throws when cancelled.
    ///   - now: the clock pushes are paced by.
    public init(
        settings: Settings = Settings(),
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        log: @escaping @Sendable (String) -> Void
    ) {
        self.settings = settings
        self.sleep = sleep
        self.now = now
        self.log = log
    }

    // MARK: - Watches

    /// Answers `client` (everything with `reset` when `after` is nil, unknown or an item a
    /// seed stored, else what changed after it) and keeps pushing until it unwatches.
    public func watch(_ session: SessionInfo, after: String?, client: TimelineClient) {
        let timeline = timeline(for: session.id)
        let changes = after.flatMap { timeline.store.changes(after: $0) }
        var watcher = Watcher(client: client, at: now())
        guard sendFirst(changes ?? timeline.store.all, reset: changes == nil, to: &watcher, session: session.id)
        else { return }
        timeline.watchers[client.id] = watcher
        startLoop(timeline)
    }

    public func unwatch(sessionId: String, clientId: UUID) {
        guard let timeline = sessions[sessionId] else { return }
        timeline.watchers[clientId] = nil
        stopLoopIfUnwatched(timeline)
    }

    /// The client disconnected: it watches nothing any more.
    public func clientGone(_ clientId: UUID) {
        for timeline in sessions.values where timeline.watchers[clientId] != nil {
            timeline.watchers[clientId] = nil
            stopLoopIfUnwatched(timeline)
        }
    }

    /// The session is gone: its pushes stop and its watchers hear nothing more.
    public func remove(sessionId: String) {
        let timeline = sessions.removeValue(forKey: sessionId)
        timeline?.loop?.cancel()
        timeline?.pacedPush?.cancel()
    }

    /// The session's latest messages (what the user asked, what the agent answered), oldest
    /// first, at most `limit`: the supervisor's view of recent work. Tool calls and plans
    /// are left out. The agent's text is untrusted; the caller bounds, cleans and fences it.
    /// A session the service holds no timeline for has none, and none is made for it.
    public func excerpts(of session: SessionInfo, limit: Int) -> [String] {
        (heldItems(session.id) ?? []).compactMap(Self.excerpt).suffix(limit)
    }

    /// Every item the session's timeline holds, oldest first (an export reads them).
    public func items(of session: SessionInfo) -> [TimelineItem] {
        timeline(for: session.id).store.all.map(\.item)
    }

    /// Every item of a timeline the service already holds, oldest first; nil when it holds
    /// none for `sessionId`. It never creates a timeline for a session no one fed or watched.
    public func heldItems(_ sessionId: String) -> [TimelineItem]? {
        sessions[sessionId]?.store.all.map(\.item)
    }

    static func excerpt(_ item: TimelineItem) -> String? {
        switch item.kind {
        case .userMessage(let text): "User: " + text
        case .assistantText(let text): "Agent: " + text
        case .toolCall, .plan, .notice, .unknown: nil
        }
    }

    // MARK: - Fed timelines

    /// Stores `items` the engine made from the session's live events (`LiveTimeline`), after
    /// forgetting every stored item when `reset`. A watcher that got nothing within
    /// `pushInterval` is sent them at once, so a first token does not wait for a tick
    /// (spec §8a); the others get them the moment their pace runs out (`schedulePacedPush`),
    /// or on an earlier tick. The store keeps at most `maxItems`, an oversized or unknown
    /// item is dropped, and a watcher that falls too far behind is reset.
    public func ingest(sessionId: String, items: [TimelineItem], reset: Bool) {
        let timeline = timeline(for: sessionId)
        if reset { timeline.clear() }
        for item in items { store(item, in: timeline) }
        if reset { timeline.store.markSeeded() }
        flush(timeline, by: .ingest)
        schedulePacedPush(timeline)
    }

    /// One push at the moment the earliest watcher the pace held back may be sent its items:
    /// at most `pushInterval` after its last message, never a whole tick (spec §8a.1: a first
    /// token within 50 ms). It waits with `sleep`. One per session at a time; it sends what
    /// is then owed and schedules the next while another watcher still waits. A cancelled
    /// one (the last unwatch, the session's removal) sends nothing.
    private func schedulePacedPush(_ timeline: SessionTimeline) {
        guard timeline.pacedPush == nil else { return }
        let now = now()
        let ends = timeline.watchers.values.filter(\.isOwed).map(\.paceEnds)
        guard let due = ends.filter({ $0 > now }).min() else { return }
        let (sleep, wait) = (sleep, due - now)
        // Cancelled when the session goes (`remove`), on this actor: a push that runs finds
        // its timeline still held.
        timeline.pacedPush = Task {
            guard (try? await sleep(wait)) != nil, !Task.isCancelled else { return }
            self.pacedPush(timeline)
        }
    }

    private func pacedPush(_ timeline: SessionTimeline) {
        timeline.pacedPush = nil
        flush(timeline, by: .ingest)
        schedulePacedPush(timeline)
    }

    /// The conversation before the live stream continues (spec §4.5: a relaunch, a terminal
    /// hand-off, a resumed conversation): it replaces whatever is stored, and watchers get
    /// it with `reset`. Live items ingested afterwards follow it in order.
    public func seed(sessionId: String, history: [TimelineItem]) {
        ingest(sessionId: sessionId, items: history, reset: true)
    }

    // MARK: - Pushing

    private func timeline(for sessionId: String) -> SessionTimeline {
        if let existing = sessions[sessionId] { return existing }
        let created = SessionTimeline(id: sessionId, capacity: settings.maxItems, maxBytes: settings.maxSessionBytes)
        sessions[sessionId] = created
        return created
    }

    private func startLoop(_ timeline: SessionTimeline) {
        guard timeline.loop == nil else { return }
        let id = timeline.id
        timeline.loop = Task { await self.run(id) }
    }

    private func stopLoopIfUnwatched(_ timeline: SessionTimeline) {
        guard timeline.watchers.isEmpty else { return }
        timeline.loop?.cancel()
        timeline.loop = nil
        timeline.pacedPush?.cancel()
        timeline.pacedPush = nil
    }

    private func run(_ sessionId: String) async {
        while (try? await sleep(settings.interval)) != nil, !Task.isCancelled {
            tick(sessionId)
        }
    }

    /// One push to each watcher with something pending.
    func tick(_ sessionId: String) {
        guard let timeline = sessions[sessionId] else { return }
        flush(timeline, by: .tick)
    }

    // MARK: - Authors

    /// The marked messages one session keeps and reads back: as many items as a session's
    /// timeline keeps by default (`Settings.maxItems`), so no mark is forgotten while its
    /// message is still shown.
    static let maxAuthorMarks = Settings().maxItems

    /// Marks the user messages `itemIds` of `sessionId` as sent by `author` (a standing grant's
    /// message, `HostEngine+Grants`). Called before the message is sent, so its item arrives
    /// marked; an item already stored is marked now and sent again.
    public func markAuthor(_ author: MessageAuthor, sessionId: String, itemIds: [String]) {
        let timeline = timeline(for: sessionId)
        var changed = false
        for id in itemIds.suffix(timeline.authors.limit) {
            timeline.authors.set(id, author)
            if let item = timeline.store.entry(id)?.item, item.author != author {
                store(item, in: timeline)
                changed = true
            }
        }
        if changed { flush(timeline, by: .ingest) }
    }

    /// `item` with its mark, when it is a user message someone else sent; the agent's items
    /// and the user's own carry none.
    private func marked(_ item: TimelineItem, in timeline: SessionTimeline) -> TimelineItem {
        guard case .userMessage = item.kind else { return item.authored(by: nil) }
        return item.authored(by: timeline.authors.value(item.id))
    }

    private func store(_ item: TimelineItem, in timeline: SessionTimeline) {
        if case .unknown = item.kind { return }
        let item = marked(item, in: timeline)
        guard let bytes = try? LineCodec.encode(item).count, bytes <= settings.maxItemBytes else {
            log("timeline: dropped item \(item.id) of session \(timeline.id): too large")
            return
        }
        let dropped = timeline.store.apply(item, bytes: bytes)
        for id in timeline.watchers.keys {
            // A dropped id may come back as another item: what a client held of it is forgotten.
            timeline.watchers[id]?.forgetTexts(of: dropped)
            timeline.watchers[id]?.enqueue(item.id, limit: settings.maxItems)
        }
    }

    /// One push to each watcher with something pending that `push` may reach now, at the
    /// watcher's own pace (`Watcher.refreshPace`).
    func flush(_ timeline: SessionTimeline, by push: Watcher.Push) {
        let now = now()
        // Only the watcher at hand can lose its watch meanwhile (`send`): the others are
        // still as copied here.
        for (id, copied) in timeline.watchers {
            var watcher = copied
            watcher.refreshPace(fixed: settings.pushInterval)
            watcher.noteFinished(newest: timeline.store.newestId, at: now, limit: settings.maxItems)
            timeline.watchers[id] = watcher
            guard watcher.mayPush(by: push, at: now, tickInterval: settings.interval) else { continue }
            if watcher.needsReset {
                watcher.clear()
                guard sendFirst(timeline.store.all, reset: true, to: &watcher, session: timeline.id) else { continue }
                watcher.sent(by: push, at: now)
            } else if !watcher.pending.isEmpty {
                // A client that could not take a message lost every watch (`send`).
                guard let sentAny = sendPending(to: &watcher, in: timeline, at: now) else { continue }
                if sentAny { watcher.sent(by: push, at: now) }
            }
            timeline.watchers[id] = watcher
        }
    }

    /// Sends the first message of `entries` (one, even when empty, for a reset) and queues
    /// the rest on `watcher`, for the next ticks. False when the client could not take it:
    /// it then loses every watch.
    func sendFirst(
        _ entries: [TimelineStore.Entry], reset: Bool, to watcher: inout Watcher, session: String
    ) -> Bool {
        let first = firstChunk(of: ArraySlice(entries))
        guard first.isEmpty == false || reset else { return true }
        guard send(Array(first), reset: reset, to: watcher.client, session: session) else { return false }
        for entry in first {
            watcher.noteWhole(entry)
        }
        for entry in entries[first.endIndex...] {
            watcher.enqueue(entry.item.id, limit: settings.maxItems)
        }
        return true
    }

    /// One message. False when the client could not take it: it then loses every watch.
    @discardableResult
    func send(_ entries: [TimelineStore.Entry], reset: Bool, to client: TimelineClient, session: String) -> Bool {
        send(.timeline(sessionId: session, items: entries.map(\.item), reset: reset), to: client)
    }

    /// One message of any kind; false (and every watch lost) as `send(_:reset:to:session:)`.
    func send(_ message: ServerMessage, to client: TimelineClient) -> Bool {
        guard client.deliver(message) else {
            clientGone(client.id)
            return false
        }
        return true
    }

    /// The longest prefix within the message limits; at least one entry unless empty.
    func firstChunk(of entries: ArraySlice<TimelineStore.Entry>) -> ArraySlice<TimelineStore.Entry> {
        var end = entries.startIndex
        var bytes = 0
        while end < entries.endIndex, end - entries.startIndex < settings.maxItemsPerMessage,
              end == entries.startIndex || bytes + entries[end].bytes <= settings.maxMessageBytes {
            bytes += entries[end].bytes
            end += 1
        }
        return entries[..<end]
    }

    // MARK: - Test hooks

    func watcherCount(_ sessionId: String) -> Int { sessions[sessionId]?.watchers.count ?? 0 }
    /// What a paced push does when it wakes, for tests that step time themselves.
    func pushDue(_ sessionId: String) { sessions[sessionId].map { flush($0, by: .ingest) } }
    func hasPacedPush(_ sessionId: String) -> Bool { sessions[sessionId]?.pacedPush != nil }
    func hasPushLoop(_ sessionId: String) -> Bool { sessions[sessionId]?.loop != nil }
    func itemCount(_ sessionId: String) -> Int? { sessions[sessionId]?.store.count }
    /// The encoded bytes of the items a session's store holds (the soak's cap check).
    func storedBytes(_ sessionId: String) -> Int? { sessions[sessionId]?.store.totalBytes }
}
