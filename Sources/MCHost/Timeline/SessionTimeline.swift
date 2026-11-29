import Foundation
import MCProtocol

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
    /// The push due when the pace of a watcher it held back runs out (`TimelineService`).
    var pacedPush: Task<Void, Never>?
    var refusalLogged = false
    /// The engine feeds it (`ingest`, `seed`): no transcript is read for it.
    var fed = false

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
    /// When it was last sent a message.
    private(set) var lastSent: ContinuousClock.Instant
    /// That message came from `ingest`: the tick then waits out `pace` too.
    private var lastByIngest = false

    /// What pushes: the service's tick, or the engine's `ingest`.
    enum Push {
        case tick, ingest
    }

    /// `at`: when it was sent the answer to its watch.
    init(client: TimelineClient, at: ContinuousClock.Instant) {
        self.client = client
        lastSent = at
    }

    /// Whether `push` may send it a message now: only after `pace` without one, except that
    /// the tick (which sets its own pace) need not wait after a message of its own or a
    /// watch's answer.
    func mayPush(by push: Push, at now: ContinuousClock.Instant, pace: Duration) -> Bool {
        (push == .tick && !lastByIngest) || now - lastSent >= pace
    }

    /// When the pace lets an ingest reach it: `pace` after its last message.
    func paceEnds(_ pace: Duration) -> ContinuousClock.Instant {
        lastSent + pace
    }

    /// It has items or a reset waiting.
    var isOwed: Bool {
        needsReset || !pending.isEmpty
    }

    mutating func sent(by push: Push, at now: ContinuousClock.Instant) {
        lastSent = now
        lastByIngest = push == .ingest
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
