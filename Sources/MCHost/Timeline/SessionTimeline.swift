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

    init(id: String, tailer: TranscriptTailer?, parser: any TimelineParser, capacity: Int, maxBytes: Int) {
        self.id = id
        self.tailer = tailer
        self.parser = parser
        freshParser = parser
        store = TimelineStore(capacity: capacity, maxBytes: maxBytes)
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
        store = TimelineStore(capacity: store.capacity, maxBytes: store.maxBytes)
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
    /// The least time between two pushes to it, as last worked out (`refreshPace`).
    private(set) var pace: Duration = .milliseconds(50)
    private var pacer = DeltaPacer()
    /// What the client holds of the text of items it was sent, for appends: at most
    /// `maxSentTexts`, the oldest forgotten first (an item without a record goes whole).
    private var sentTexts: [String: SentText] = [:]
    private var sentOrder: [String] = []
    /// Items sent appends since they last went whole, and when the last append went.
    private var appended: [String: ContinuousClock.Instant] = [:]
    /// Items that go whole next, appends or not (`noteFinished`).
    private var owedWhole: Set<String> = []

    static let maxSentTexts = 32
    /// An appended item that has not grown for this long has finished.
    static let finishQuiet: Duration = .seconds(1)

    /// The client holds the first `scalars` of an item's text, as of `rewrites`.
    struct SentText: Equatable {
        let rewrites: Int
        let scalars: Int
    }

    /// What pushes: the service's tick, or the engine's `ingest`.
    enum Push {
        case tick, ingest
    }

    /// `at`: when it was sent the answer to its watch.
    init(client: TimelineClient, at: ContinuousClock.Instant) {
        self.client = client
        lastSent = at
    }

    /// Works out `pace` for the client's pacing: `fixed` is the service's `pushInterval`; an
    /// `adaptive` client's widens with what waits in its outbox (`DeltaPacer`); a `slow` one
    /// (an older client, sent whole items) gets `DeltaPacer.slowest` at least.
    mutating func refreshPace(fixed: Duration) {
        switch client.pacing {
        case .fixed: pace = fixed
        case .adaptive: pace = pacer.pace(backlog: client.backlog())
        case .slow: pace = max(fixed, .milliseconds(Int(DeltaPacer.slowest * 1_000)))
        }
    }

    /// Whether `push` may send it a message now: only after `pace` without one, except that
    /// the tick (which sets its own pace, `tickInterval`) need not wait after a message of
    /// its own or a watch's answer: always for a transcript, and for a fed session while
    /// `pace` is no longer than the tick (a wider pace holds the stream's updates apart).
    func mayPush(by push: Push, at now: ContinuousClock.Instant, tickInterval: Duration, fed: Bool) -> Bool {
        (push == .tick && !lastByIngest && (!fed || pace <= tickInterval)) || now - lastSent >= pace
    }

    /// When the pace lets an ingest reach it: `pace` after its last message.
    var paceEnds: ContinuousClock.Instant {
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

    /// Nothing pending, no reset owed, no text known to be held.
    mutating func clear() {
        pending = []
        pendingSet = []
        needsReset = false
        sentTexts = [:]
        sentOrder = []
        appended = [:]
        owedWhole = []
    }

    mutating func markReset() {
        clear()
        needsReset = true
    }

    // MARK: Appends

    /// What the client holds of `entry`'s text when the rest may go as an append: it
    /// announced appends, was sent this item, and the item only grew since.
    func heldText(of entry: TimelineStore.Entry) -> SentText? {
        guard client.appends, !owedWhole.contains(entry.item.id), let held = sentTexts[entry.item.id],
              held.rewrites == entry.rewrites, held.scalars <= entry.scalars
        else { return nil }
        return held
    }

    /// The client now holds `entry` whole.
    mutating func noteWhole(_ entry: TimelineStore.Entry) {
        appended[entry.item.id] = nil
        owedWhole.remove(entry.item.id)
        noteText(of: entry, scalars: entry.scalars)
    }

    /// The client was sent an append to `entry` at `now`.
    mutating func noteAppended(_ entry: TimelineStore.Entry, scalars: Int, at now: ContinuousClock.Instant) {
        appended[entry.item.id] = now
        noteText(of: entry, scalars: scalars)
    }

    /// An item that was sent appends gets one whole copy once it has finished: another item
    /// came after it (`newest` is not it), or it has not grown for `finishQuiet`. A client
    /// whose text went astray without its offsets showing it then still ends with the
    /// host's text (the review's ruling on N2).
    mutating func noteFinished(newest: String?, at now: ContinuousClock.Instant, limit: Int) {
        for (id, last) in appended where id != newest || now - last >= Self.finishQuiet {
            appended[id] = nil
            owedWhole.insert(id)
            // Last in line: the client holds the item already, and a newer item's first
            // token is not held up by the copy.
            removePending { $0 == id }
            enqueue(id, limit: limit)
        }
    }

    /// The client now holds the first `scalars` of `entry`'s text.
    mutating func noteText(of entry: TimelineStore.Entry, scalars: Int) {
        guard client.appends, entry.item.kind.appendableText != nil else { return }
        let id = entry.item.id
        if sentTexts.updateValue(SentText(rewrites: entry.rewrites, scalars: scalars), forKey: id) == nil {
            sentOrder.append(id)
            if sentOrder.count > Self.maxSentTexts {
                sentTexts[sentOrder.removeFirst()] = nil
            }
        }
    }
}
