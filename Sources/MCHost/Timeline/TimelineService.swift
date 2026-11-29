import Foundation
import MCProtocol

/// One connected client as the timeline sees it: an id, and a way to hand it a message.
/// `deliver` returns false when the client cannot take more (it fell behind or is gone);
/// the client then loses every watch.
public struct TimelineClient: Sendable {
    public let id: UUID
    let deliver: @Sendable (ServerMessage) -> Bool

    public init(id: UUID = UUID(), deliver: @escaping @Sendable (ServerMessage) -> Bool) {
        self.id = id
        self.deliver = deliver
    }
}

/// Serves each session's conversation: one transcript tailer and one parser per session,
/// a bounded item store, and the clients watching it.
///
/// A session is tailed while at least one client watches it; its store and read offset are
/// kept when the last watcher leaves, so watching again resumes where reading stopped.
/// Pushes are batched per watcher: at most one message per `interval` and session, at most
/// `maxItemsPerMessage` items and `maxMessageBytes` of encoded items per message. The answer
/// to a watch (and a reset) is paced the same way: its first message goes at once, the rest
/// follow one per tick, so a large store never floods a client's buffer (review R2 M-4).
public actor TimelineService {
    public struct Settings: Sendable {
        /// How often a watched transcript is read and pending items are pushed.
        public var interval: Duration = .milliseconds(100)
        /// Items kept per session (the oldest go first, the newest plan stays).
        public var maxItems = 5_000
        public var maxItemsPerMessage = 256
        /// Encoded items per message; a larger single item is dropped. It holds a message at
        /// `LiveTimeline.maxTextBytes` even when every character encodes as two bytes, and is
        /// well within the line cap.
        public var maxMessageBytes = 768 * 1_024
        public var maxLineBytes = TranscriptTailer.defaultMaxLineBytes
        public var readBudget = TranscriptTailer.defaultReadBudget

        public init() {}
    }

    public typealias ParserFactory = @Sendable (SessionInfo) -> any TimelineParser

    /// Each agent's transcript directory; transcripts are only read from under their
    /// session's agent's root. An agent without a root has no timeline.
    nonisolated let roots: [AgentKind: URL]
    private let locate: @Sendable (SessionInfo) -> URL?
    private let makeParser: ParserFactory
    let settings: Settings
    private let sleep: @Sendable (Duration) async throws -> Void
    private let log: @Sendable (String) -> Void
    private var sessions: [String: SessionTimeline] = [:]

    /// - Parameters:
    ///   - roots: per agent, the directory its transcripts are read from.
    ///   - locate: a session's transcript before any hook reported one (`nil`: unknown).
    ///   - sleep: waits between reads; throws when cancelled.
    public init(
        roots: [AgentKind: URL],
        locate: @escaping @Sendable (SessionInfo) -> URL?,
        makeParser: @escaping ParserFactory,
        settings: Settings = Settings(),
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        log: @escaping @Sendable (String) -> Void
    ) {
        self.roots = roots
        self.locate = locate
        self.makeParser = makeParser
        self.settings = settings
        self.sleep = sleep
        self.log = log
    }

    /// Claude Code sessions read `~/.claude/projects` (found by the path rule), Codex
    /// sessions `~/.codex/sessions` (found only through a reported rollout path).
    public static func agents(
        home: String,
        makeParser: @escaping ParserFactory = TimelineService.parser(for:),
        log: @escaping @Sendable (String) -> Void
    ) -> TimelineService {
        TimelineService(
            roots: [.claude: ClaudeTranscriptPath.allowedRoot(home: home), .codex: CodexRolloutPath.allowedRoot(home: home)],
            locate: { session in
                guard session.agent == .claude else { return nil }
                return ClaudeTranscriptPath.resolve(cwd: session.projectPath, sessionId: session.id, home: home)
            },
            makeParser: makeParser,
            log: log
        )
    }

    /// The parser for the session's agent: Codex rollouts, else Claude Code transcripts.
    @Sendable public static func parser(for session: SessionInfo) -> any TimelineParser {
        session.agent == .codex ? CodexRolloutParser() : ClaudeTranscriptParser()
    }

    /// `path` when it is a transcript `agent` may have written: under its `root` and named
    /// the way the agent names them. Else `nil`.
    static func validate(_ path: String, agent: AgentKind, root: URL) -> URL? {
        agent == .codex ? CodexRolloutPath.validate(path, root: root) : ClaudeTranscriptPath.validate(path, root: root)
    }

    // MARK: - Watches

    /// Reads what is new, answers `client` (everything with `reset` when `after` is nil or
    /// unknown, else what changed after it) and keeps pushing until it unwatches.
    public func watch(_ session: SessionInfo, after: String?, client: TimelineClient) {
        let timeline = timeline(for: session)
        ingest(timeline)
        let changes = after.flatMap { timeline.store.changes(after: $0) }
        var watcher = Watcher(client: client)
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

    /// The session is gone: tailing stops and its watchers hear nothing more.
    public func remove(sessionId: String) {
        sessions.removeValue(forKey: sessionId)?.loop?.cancel()
    }

    /// The session's agent now writes `path` (after `/clear`, a fork or a resume, or the
    /// rollout a Codex session reported): reading restarts there, and watchers get the new
    /// conversation with `reset`. False, and nothing changes, when the agent has no root or
    /// `validate` refuses the path.
    public func move(_ session: SessionInfo, to path: String) -> Bool {
        guard let root = roots[session.agent], let transcript = Self.validate(path, agent: session.agent, root: root)
        else { return false }
        let timeline = timeline(for: session)
        // The transcript already read (a compaction, or the one found at the first watch):
        // reading goes on, nothing is sent again (review R2 M-3).
        guard timeline.tailer?.path != transcript.path else { return true }
        timeline.restart(tailer: makeTailer(transcript, root: root), parser: makeParser(session))
        return true
    }

    /// The session's latest messages (what the user asked, what the agent answered), oldest
    /// first, at most `limit`: the supervisor's view of recent work. Tool calls and plans
    /// are left out. Transcript text is untrusted; the caller bounds, cleans and fences it.
    public func excerpts(of session: SessionInfo, limit: Int) -> [String] {
        let timeline = timeline(for: session)
        ingest(timeline)
        return timeline.store.all.compactMap { Self.excerpt($0.item) }.suffix(limit)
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
    /// forgetting every stored item when `reset`, and pushes them to its watchers at once:
    /// `LiveTimeline` already paces a growing message, and the first token must not wait for
    /// a tick (spec §8a). Bounds apply as for a transcript: the store keeps at most
    /// `maxItems`, an oversized or unknown item is dropped.
    ///
    /// A session first seen here is fed, not tailed: no transcript is read for it, even when
    /// a client watches it later.
    public func ingest(sessionId: String, items: [TimelineItem], reset: Bool) {
        let timeline = fed(sessionId)
        if reset { timeline.clear() }
        for item in items { store(item, in: timeline) }
        flush(timeline)
    }

    /// The conversation before the live stream continues (spec §4.5: a relaunch, a terminal
    /// hand-off, a resumed conversation): it replaces whatever is stored, and watchers get
    /// it with `reset`. Live items ingested afterwards follow it in order.
    public func seed(sessionId: String, history: [TimelineItem]) {
        ingest(sessionId: sessionId, items: history, reset: true)
    }

    /// The session's timeline; a new one reads no transcript. Its parser only stands in
    /// until `move` gives it a transcript and that agent's parser.
    private func fed(_ sessionId: String) -> SessionTimeline {
        if let existing = sessions[sessionId] { return existing }
        let created = SessionTimeline(id: sessionId, tailer: nil, parser: ClaudeTranscriptParser(), capacity: settings.maxItems)
        sessions[sessionId] = created
        return created
    }

    // MARK: - Reading and pushing

    private func timeline(for session: SessionInfo) -> SessionTimeline {
        if let existing = sessions[session.id] { return existing }
        let tailer = roots[session.agent].flatMap { root in locate(session).map { makeTailer($0, root: root) } }
        let created = SessionTimeline(
            id: session.id, tailer: tailer, parser: makeParser(session), capacity: settings.maxItems)
        sessions[session.id] = created
        return created
    }

    private func makeTailer(_ transcript: URL, root: URL) -> TranscriptTailer {
        TranscriptTailer(
            path: transcript.path, allowedRoot: root.path,
            maxLineBytes: settings.maxLineBytes, readBudget: settings.readBudget)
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
    }

    private func run(_ sessionId: String) async {
        while (try? await sleep(settings.interval)) != nil, !Task.isCancelled {
            tick(sessionId)
        }
    }

    /// One read of the transcript, then one push to each watcher with something pending.
    func tick(_ sessionId: String) {
        guard let timeline = sessions[sessionId] else { return }
        ingest(timeline)
        flush(timeline)
    }

    private func ingest(_ timeline: SessionTimeline) {
        guard var tailer = timeline.tailer else { return }
        let outcome = tailer.poll { event in
            switch event {
            case .reset:
                timeline.restart(tailer: nil, parser: timeline.freshParser)
            case .line(let line):
                for item in timeline.parser.consume(line: line) { store(item, in: timeline) }
            }
        }
        timeline.tailer = tailer
        if outcome == .refused, !timeline.refusalLogged {
            log("timeline: refused to read \(tailer.path) for session \(timeline.id)")
        }
        timeline.refusalLogged = outcome == .refused
    }

    private func store(_ item: TimelineItem, in timeline: SessionTimeline) {
        if case .unknown = item.kind { return }
        guard let bytes = try? LineCodec.encode(item).count, bytes <= settings.maxMessageBytes else {
            log("timeline: dropped item \(item.id) of session \(timeline.id): too large")
            return
        }
        timeline.store.apply(item, bytes: bytes)
        for id in timeline.watchers.keys {
            timeline.watchers[id]?.enqueue(item.id, limit: settings.maxItems)
        }
    }

    private func flush(_ timeline: SessionTimeline) {
        for (id, watcher) in timeline.watchers {
            if watcher.needsReset {
                var fresh = watcher
                fresh.clear()
                guard sendFirst(timeline.store.all, reset: true, to: &fresh, session: timeline.id) else { continue }
                timeline.watchers[id] = fresh
            } else if !watcher.pending.isEmpty {
                // Ids dropped from the store since they were queued are skipped.
                let ready = watcher.pending.compactMap { timeline.store.entry($0) }
                let batch = firstChunk(of: ArraySlice(ready))
                let sent = Set(batch.map(\.item.id))
                timeline.watchers[id]?.removePending { sent.contains($0) || timeline.store.entry($0) == nil }
                send(Array(batch), reset: false, to: watcher.client, session: timeline.id)
            }
        }
    }

    /// Sends the first message of `entries` (one, even when empty, for a reset) and queues
    /// the rest on `watcher`, for the next ticks. False when the client could not take it:
    /// it then loses every watch.
    private func sendFirst(
        _ entries: [TimelineStore.Entry], reset: Bool, to watcher: inout Watcher, session: String
    ) -> Bool {
        let first = firstChunk(of: ArraySlice(entries))
        guard first.isEmpty == false || reset else { return true }
        guard send(Array(first), reset: reset, to: watcher.client, session: session) else { return false }
        for entry in entries[first.endIndex...] {
            watcher.enqueue(entry.item.id, limit: settings.maxItems)
        }
        return true
    }

    /// One message. False when the client could not take it: it then loses every watch.
    @discardableResult
    private func send(_ entries: [TimelineStore.Entry], reset: Bool, to client: TimelineClient, session: String) -> Bool {
        let message = ServerMessage.timeline(sessionId: session, items: entries.map(\.item), reset: reset)
        guard client.deliver(message) else {
            clientGone(client.id)
            return false
        }
        return true
    }

    /// The longest prefix within the message limits; at least one entry unless empty.
    private func firstChunk(of entries: ArraySlice<TimelineStore.Entry>) -> ArraySlice<TimelineStore.Entry> {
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
    func isTailing(_ sessionId: String) -> Bool { sessions[sessionId]?.loop != nil }
    func itemCount(_ sessionId: String) -> Int? { sessions[sessionId]?.store.count }
}

/// One session's reading state, owned by the service actor.
final class SessionTimeline {
    let id: String
    var tailer: TranscriptTailer?
    var parser: any TimelineParser
    /// `parser` as it was made, before it read a line: what a truncated transcript restarts with.
    private(set) var freshParser: any TimelineParser
    var store: TimelineStore
    var watchers: [UUID: Watcher] = [:]
    var loop: Task<Void, Never>?
    var refusalLogged = false

    init(id: String, tailer: TranscriptTailer?, parser: any TimelineParser, capacity: Int) {
        self.id = id
        self.tailer = tailer
        self.parser = parser
        freshParser = parser
        store = TimelineStore(capacity: capacity)
    }

    /// Forgets every item: a fresh parser (and, when given, a new transcript), and every
    /// watcher gets the store again with `reset` on the next push.
    func restart(tailer newTailer: TranscriptTailer?, parser newParser: any TimelineParser) {
        if let newTailer { tailer = newTailer }
        parser = newParser
        freshParser = newParser
        clear()
    }

    /// Forgets every item; every watcher gets the store again with `reset` on the next push.
    func clear() {
        store = TimelineStore(capacity: store.capacity)
        for id in watchers.keys {
            watchers[id]?.markReset()
        }
    }
}

/// What one client still has to receive for one session.
struct Watcher {
    let client: TimelineClient
    /// Ids stored or replaced since the last push, in arrival order, without repeats.
    private(set) var pending: [String] = []
    private var pendingSet: Set<String> = []
    /// The client is sent the whole store with `reset` instead.
    private(set) var needsReset = false

    init(client: TimelineClient) {
        self.client = client
    }

    /// Past `limit` pending ids the watcher is reset instead, so pending stays bounded.
    mutating func enqueue(_ id: String, limit: Int) {
        guard !needsReset, pendingSet.insert(id).inserted else { return }
        pending.append(id)
        if pending.count > limit { markReset() }
    }

    mutating func removePending(where shouldRemove: (String) -> Bool) {
        pending.removeAll(where: shouldRemove)
        pendingSet = Set(pending)
    }

    /// Nothing pending, no reset owed.
    mutating func clear() {
        pending = []
        pendingSet = []
        needsReset = false
    }

    mutating func markReset() {
        clear()
        needsReset = true
    }
}
