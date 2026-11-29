import Foundation
import MCClient
import MCProtocol

/// Working without the host: queued actions, the cached state, and the link's quality.
///
/// While the connection is coming back (`connecting`, `reconnecting`), verdicts and
/// messages are queued instead of sent and shown as "Will send when reconnected". Once a
/// snapshot arrives on a live link they are checked against it and sent in order: a verdict
/// only while its decision is still pending (the host also refuses stale ones), a message
/// only within `OfflineQueue.messageLifetime` and while its session exists.
extension AppModel {
    /// The link is down but expected back, so actions wait in the queue.
    public var isQueueing: Bool {
        switch connection {
        case .connecting, .reconnecting: true
        case .connected, .failed: false
        }
    }

    /// Text can go to a session: now, or (queued) once the link is back.
    public var canWriteToSession: Bool {
        connection == .connected || isQueueing
    }

    /// The queued chips, oldest first.
    public var queuedActions: [QueuedAction] { queue.items }

    // MARK: Queueing

    /// Queues a verdict and hides its card, as if sent. Refused with a toast when full.
    func enqueueVerdict(_ record: DecisionRecord, verdict: Verdict, message: String?) {
        let verb = verdict == .allow ? "Approve" : "Deny"
        let label = verb + " “" + CardText.plain(record.headline, maxLength: Limits.headline) + "”"
        guard enqueue(.decide(record, verdict: verdict, message: message), label: label) else { return }
        pending.removeAll { $0.id == record.id }
        rebuild(userInitiated: true)
    }

    /// Queues a message under the `clientId` it will be sent with; false when the queue is full.
    @discardableResult
    func enqueueText(_ session: SessionInfo, text: String, clientId: UUID, mentions: [Mention] = []) -> Bool {
        let label = "Message to " + SessionRowModel(session).name + ": " + CardText.plain(text, maxLength: Limits.summary)
        return enqueue(.sendText(sessionId: session.id, text: text, clientId: clientId, mentions: mentions), label: label)
    }

    @discardableResult
    private func enqueue(_ kind: QueuedAction.Kind, label: String) -> Bool {
        guard let longer = queue.adding(QueuedAction(kind: kind, queuedAt: clock(), label: label)) else {
            showToast(.error, Self.queueFullMessage)
            return false
        }
        queue = longer
        return true
    }

    static let queueFullMessage = "Too many actions waiting for the connection — try again once it is back."

    /// Takes a queued action back; a verdict's card returns.
    public func cancelQueued(_ id: UUID) {
        guard let item = queue.items.first(where: { $0.id == id }) else { return }
        queue = queue.removing(id)
        if case .decide(let record, _, _) = item.kind {
            pending.append(record)
            rebuild(userInitiated: true)
        }
    }

    // MARK: Link events

    /// A live snapshot: queued actions it makes stale are dropped, and the state is live.
    func hostSnapshotArrived(sessions: [SessionInfo], pending: [DecisionRecord]) {
        hasFreshSnapshot = true
        offlineSince = nil
        let pendingIds = Set(pending.map(\.id))
        let sessionIds = Set(sessions.map(\.id))
        prune(isPending: pendingIds.contains, hasSession: sessionIds.contains)
        dropChangedVerdicts(pending)
    }

    /// A queued verdict is sent only on the record it was given on: when the host now lists the
    /// decision changed, or `admitted` no longer accepts the verdict, it is dropped and the card
    /// comes back, as a lost verdict does (`retryLostVerdicts`).
    private func dropChangedVerdicts(_ pending: [DecisionRecord]) {
        let current = Dictionary(pending.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for item in queue.items {
            guard case .decide(let queued, let verdict, _) = item.kind, let record = current[queued.id],
                  record != queued || Self.admitted(.empty, for: record, verdict: verdict) == nil
            else { continue }
            queue = queue.removing(item.id)
            showToast(.error, Self.lostMessage(record))
        }
    }

    /// Drops what can no longer be sent: expired messages, actions on vanished sessions.
    func pruneQueue() {
        guard !queue.items.isEmpty else { return }
        let sessionIds = Set(sessions.map(\.id))
        prune(isPending: { _ in true }, hasSession: sessionIds.contains)
    }

    private func prune(isPending: (UUID) -> Bool, hasSession: (String) -> Bool) {
        let (kept, dropped) = queue.pruned(now: clock(), isPending: isPending, hasSession: hasSession)
        guard !dropped.isEmpty else { return }
        queue = kept
        showToast(.conflict, Self.droppedMessage(dropped))
    }

    /// A decision was resolved elsewhere (or expired) while its verdict waited here.
    func dropQueuedVerdict(for record: DecisionRecord) {
        guard let item = queue.items.first(where: { $0.decisionId == record.id }) else { return }
        queue = queue.removing(item.id)
        showToast(.conflict, Self.conflictMessage(record) + " Your queued verdict was dropped.")
    }

    static func droppedMessage(_ dropped: [QueuedAction]) -> String {
        dropped.count == 1
            ? "Not sent: " + dropped[0].label + " (no longer possible)."
            : "\(dropped.count) queued actions were no longer possible and were not sent."
    }

    /// Sends the queue, in order, once the link is live and a snapshot has checked it.
    func flushQueueIfLive() {
        guard connection == .connected, hasFreshSnapshot, !queue.items.isEmpty else { return }
        let items = queue.items
        queue = OfflineQueue()
        for item in items {
            switch item.kind {
            case .decide(let record, let verdict, let message):
                inFlight[record.id] = InFlightVerdict(
                    record: record, verdict: verdict, message: message, resendable: record.plan == nil && record.form == nil)
                onSend(item.message)
            case .sendText(let sessionId, let text, let clientId, let mentions):
                // Its chip shows from now on, under the id it was queued with.
                deliver(text, to: sessionId, clientId: clientId, mentions: mentions)
            }
        }
    }

    /// The link went down: the state on screen is now as of this moment.
    func linkLost() {
        latency = nil
        guard hasFreshSnapshot else { return }
        hasFreshSnapshot = false
        offlineSince = clock()
    }

    // MARK: Cache and quality

    /// Shows a cached state while the host is unreachable (never over a live one). Its
    /// drafts go back into the sessions listed either way (`AppModel+DraftCache`).
    public func restore(_ cached: CachedState) {
        restoreDrafts(cached.drafts ?? [], listed: hasFreshSnapshot ? sessions : cached.sessions)
        guard !hasFreshSnapshot else { return }
        sessions = cached.sessions
        pending = cached.pending
        mergeDecided(cached.resolved)
        offlineSince = cached.savedAt
        rebuild(userInitiated: false)
        // Least recently viewed first, so the most recent ones stay when the cache is full.
        for timeline in cached.timelines.reversed() {
            restoreTimeline(sessionId: timeline.sessionId, items: timeline.items)
        }
    }

    /// What to cache now: the state on screen and the recorded timelines.
    public func cacheState(host: String, timelines: [CachedTimeline]) -> CachedState {
        CachedState(
            savedAt: offlineSince ?? clock(), host: host, sessions: sessions,
            pending: pending + queue.items.compactMap { item in
                guard case .decide(let record, _, _) = item.kind else { return nil }
                return record
            },
            resolved: decided, timelines: timelines, drafts: cachedDrafts()
        )
    }

    public func apply(latency: Duration?) {
        self.latency = connection == .connected ? latency : nil
    }
}
