import Foundation
import MCClient
import MCProtocol

/// The link's one quiet sign (spec §7a row 3): nothing for the first
/// `LinkMemory.chipDelay` of a drop, so a blip never shows; then "Reconnecting…" until it is
/// back. "Syncing…" while the link is back but held messages still wait for the snapshot.
public enum ReconnectChip: Equatable, Sendable {
    case reconnecting
    case syncing
}

/// What the model keeps about the link between its events (`AppModel+Offline`).
struct LinkMemory {
    /// How long a drop lasts before the chip shows.
    static let chipDelay: TimeInterval = 1
    /// When the live link dropped; nil while it is live, or before it ever was.
    var droppedAt: Date?
    /// A link was live during this run: a drop is then a drop, not a first connect.
    var wasLive = false
    /// The Studio takes a repeated `clientId` once (it announced `HostFeature.confirmsInput`
    /// or answered a message with `inputState`). Kept across drops: the Studio that comes
    /// back is the one that went, until a new link says otherwise.
    var confirmsInputs = false
    /// The current link's catch-up ran: messages sent before the drop that were never
    /// confirmed went again, then the held ones.
    var caughtUp = false
    /// Per watched session, the rows the reader had in view when a reset came: the window
    /// stays at least this wide until the reset's rows have arrived (`AppModel+Timeline`).
    var windowFloors: [String: Int] = [:]
    /// Runs its closure after a delay in seconds (tests run it on their own clock).
    var schedule: TimelineFlow.Scheduler = { delay, body in TimelineFlow.run(after: delay, body) }
}

/// Working without the host: held messages, queued verdicts, the cached state, the
/// reconnect chip, and the link's quality.
///
/// While the connection is coming back (`connecting`, `reconnecting`) the composer stays live
/// (spec R26): a message is held (`HeldSends`), shown as "Waiting for the Studio", and can be
/// cancelled. A verdict is queued and shown as "Will send when reconnected". Once a snapshot
/// arrives on a live link the catch-up runs, in this order:
/// 1. queued verdicts, each only while its decision is still pending as it was given;
/// 2. messages sent before the drop that the Studio never confirmed, again under their own
///    `clientId` (the Studio takes a repeated id once; never to a Studio that does not say so);
/// 3. held messages, oldest first, under the `clientId` they were held with.
/// New messages are held until it has run, so nothing overtakes them.
extension AppModel {
    /// The link is down but expected back, so actions wait.
    public var isQueueing: Bool {
        switch connection {
        case .connecting, .reconnecting: true
        case .connected, .failed: false
        }
    }

    /// Text can go to a session: now, or (held) once the link is back.
    public var canWriteToSession: Bool {
        connection == .connected || isQueueing
    }

    /// A message is held rather than sent: the link is down, or back without its catch-up.
    var holdsSends: Bool {
        isQueueing || (connection == .connected && !link.caughtUp)
    }

    /// The composer of `sessionId`: live while the link is down too, never only because of it.
    func composerState(_ sessionId: String) -> ConversationPhase.ComposerState {
        ConversationPhase.composerState(isEnded: liveSession(sessionId) == nil, isConnected: canWriteToSession)
    }

    /// The queued verdicts' chips, oldest first.
    public var queuedActions: [QueuedAction] { queue.items }

    /// The held messages of `sessionId`, oldest first.
    public func held(for sessionId: String) -> [HeldSend] {
        heldSends.held(for: sessionId)
    }

    /// The big banner shows only before the first live link of this run (a cached state, or
    /// a Studio not reached yet) and for a link that failed for good. A drop shows the chip.
    public var showsConnectionBanner: Bool {
        switch connection {
        case .connected: false
        case .failed: true
        case .connecting, .reconnecting: !link.wasLive
        }
    }

    // MARK: Holding

    /// Queues a verdict and hides its card, as if sent. Refused with a toast when full.
    func enqueueVerdict(_ record: DecisionRecord, verdict: Verdict, message: String?) {
        let verb = verdict == .allow ? "Approve" : "Deny"
        let label = verb + " “" + CardText.plain(record.headline, maxLength: Limits.headline) + "”"
        let action = QueuedAction(kind: .decide(record, verdict: verdict, message: message), queuedAt: clock(), label: label)
        guard let longer = queue.adding(action) else { return showToast(.error, Self.queueFullMessage) }
        queue = longer
        pending.removeAll { $0.id == record.id }
        rebuild(userInitiated: true)
    }

    static let queueFullMessage = "Too many actions waiting for the connection — try again once it is back."

    /// Holds a message under the `clientId` it will be sent with; false (with a toast) when
    /// `HeldSends.capacity` wait already.
    @discardableResult
    func hold(_ text: String, to sessionId: String, clientId: UUID, mentions: [Mention]) -> Bool {
        let send = HeldSend(id: clientId, sessionId: sessionId, text: text, mentions: mentions, heldAt: clock())
        guard let more = heldSends.adding(send) else {
            showToast(.error, HeldSends.fullMessage)
            return false
        }
        heldSends = more
        // Back, but not caught up yet: say why the message waits.
        if connection == .connected {
            reconnectChip = .syncing
        }
        return true
    }

    /// "Cancel" on a held message: it is not sent, and its text (with its mentions) goes back
    /// into the composer, after what is there.
    public func cancelHeld(_ id: UUID, sessionId: String) {
        guard let send = heldSends.items.first(where: { $0.id == id && $0.sessionId == sessionId }) else { return }
        heldSends = heldSends.removing(id)
        returnToComposer(send.text, mentions: send.mentions, in: sessionId)
    }

    /// Takes a queued verdict back; its card returns.
    public func cancelQueued(_ id: UUID) {
        guard let item = queue.items.first(where: { $0.id == id }) else { return }
        queue = queue.removing(id)
        pending.append(item.record)
        rebuild(userInitiated: true)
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
            guard let record = current[item.decisionId],
                  record != item.record || Self.admitted(.empty, for: record, verdict: item.verdict) == nil
            else { continue }
            queue = queue.removing(item.id)
            showToast(.error, Self.lostMessage(record))
        }
    }

    /// Drops what can no longer be sent: verdicts and messages for sessions that are gone.
    func pruneQueue() {
        guard !queue.items.isEmpty || !heldSends.isEmpty else { return }
        let sessionIds = Set(sessions.map(\.id))
        prune(isPending: { _ in true }, hasSession: sessionIds.contains)
    }

    private func prune(isPending: (UUID) -> Bool, hasSession: (String) -> Bool) {
        let (keptSends, droppedSends) = heldSends.pruned(isLive: hasSession)
        if !droppedSends.isEmpty {
            heldSends = keptSends
            showToast(.conflict, Self.droppedMessage(droppedSends))
        }
        // A session handed to a terminal takes no message from here: a note, not an error.
        let (sendable, inTerminal) = heldSends.pruned { !isInTerminal($0) }
        if !inTerminal.isEmpty {
            heldSends = sendable
            showToast(.info, Self.inTerminalMessage(inTerminal))
        }
        let (kept, dropped, expired) = queue.pruned(now: clock(), isPending: isPending, hasSession: hasSession)
        guard !dropped.isEmpty || !expired.isEmpty else { return }
        queue = kept
        if !expired.isEmpty {
            // Too old to send on its own: the card comes back to decide again.
            let shown = Set(pending.map(\.id))
            pending += expired.map(\.record).filter { !shown.contains($0.id) }
            rebuild(userInitiated: false)
            showToast(.conflict, Self.expiredMessage(expired))
        }
        if !dropped.isEmpty {
            showToast(.conflict, Self.droppedMessage(dropped))
        }
    }

    static func expiredMessage(_ expired: [QueuedAction]) -> String {
        expired.count == 1
            ? "Not sent: " + expired[0].label + " waited over 10 minutes. Decide again."
            : "\(expired.count) queued verdicts waited over 10 minutes and were not sent. Decide again."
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

    static func inTerminalMessage(_ dropped: [HeldSend]) -> String {
        dropped.count == 1
            ? "Not sent: “" + CardText.plain(dropped[0].text, maxLength: Limits.summary) + "” (the session is open in a terminal)."
            : "\(dropped.count) waiting messages were not sent: their sessions are open in a terminal."
    }

    static func droppedMessage(_ dropped: [HeldSend]) -> String {
        dropped.count == 1
            ? "Not sent: “" + CardText.plain(dropped[0].text, maxLength: Limits.summary) + "” (its session ended)."
            : "\(dropped.count) waiting messages were not sent: their sessions ended."
    }

    /// Runs the catch-up (see the type's notes) once the link is live and a snapshot has
    /// checked what waits. Called after every event: does nothing once it has run.
    func flushQueueIfLive() {
        guard connection == .connected, hasFreshSnapshot else { return }
        noteStudioConfirms()
        let items = queue.items
        if !items.isEmpty {
            queue = OfflineQueue()
            for item in items {
                let record = item.record
                inFlight[record.id] = InFlightVerdict(
                    record: record, verdict: item.verdict, message: item.note, resendable: record.plan == nil && record.form == nil)
                onSend(item.message)
            }
        }
        guard !link.caughtUp else { return }
        link.caughtUp = true
        if reconnectChip == .syncing {
            reconnectChip = nil
        }
        resendUnconfirmed()
        pruneQueue()
        let held = heldSends.items
        guard !held.isEmpty else { return }
        heldSends = HeldSends()
        for send in held {
            // Its chip and its echo show from now on, under the id it was held with.
            deliver(send.text, to: send.sessionId, clientId: send.id, mentions: send.mentions)
        }
    }

    /// Learns whether the Studio takes a repeated `clientId` once: from every non-empty
    /// feature announcement (`apply(hostFeatures:)`), every `inputState` it answers, and each
    /// catch-up.
    func noteStudioConfirms() {
        let confirms = hostConfirmsInputs || hostFeatures.contains(.confirmsInput)
        // An empty set is no word at all (a link that just ended announces nothing).
        guard confirms || !hostFeatures.isEmpty, link.confirmsInputs != confirms else { return }
        link.confirmsInputs = confirms
    }

    /// Messages sent before the drop that the Studio never confirmed go again under their own
    /// `clientId`: it may never have had them, and it takes one it had once.
    private func resendUnconfirmed() {
        guard link.confirmsInputs else { return }
        for session in sessions {
            for input in sentInputs.pending(for: session.id) where input.state == nil && !input.isTakingBack {
                onSend(.sendText(
                    sessionId: session.id, text: input.text, clientId: input.id, mentions: input.mentions.isEmpty ? nil : input.mentions))
            }
        }
    }

    /// The link is live again: the chip goes at once, without a word, unless held messages
    /// still wait for the catch-up ("Syncing…").
    func linkRestored() {
        link.wasLive = true
        link.droppedAt = nil
        let chip: ReconnectChip? = link.caughtUp || heldSends.isEmpty ? nil : .syncing
        if reconnectChip != chip {
            reconnectChip = chip
        }
    }

    /// The link went down: the state on screen is now as of this moment, the catch-up runs
    /// again on the next link, and the chip is due in `LinkMemory.chipDelay`.
    func linkLost() {
        latency = nil
        link.caughtUp = false
        // A removal or an add waiting on the Studio's answer will not get it (P1 review).
        projectSources.pendingRemoval = nil
        projectSources.queuedAdd = nil
        noteDrop()
        guard hasFreshSnapshot else { return }
        hasFreshSnapshot = false
        offlineSince = clock()
    }

    /// Starts the chip's delay at the first drop of a live link; a failed link has the banner.
    private func noteDrop() {
        guard isQueueing, link.wasLive else {
            link.droppedAt = nil
            reconnectChip = nil
            return
        }
        guard link.droppedAt == nil else { return }
        // Down again before the catch-up: "Syncing…" gives way to the drop's own chip.
        if reconnectChip == .syncing {
            reconnectChip = nil
        }
        link.droppedAt = clock()
        link.schedule(LinkMemory.chipDelay) { [weak self] in self?.refreshReconnectChip() }
    }

    /// Shows the chip once the drop has lasted `LinkMemory.chipDelay` (also on every tick).
    func refreshReconnectChip() {
        guard reconnectChip == nil, isQueueing, let since = link.droppedAt,
              clock().timeIntervalSince(since) >= LinkMemory.chipDelay else { return }
        reconnectChip = .reconnecting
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
            pending: pending + queue.items.map(\.record),
            resolved: decided, timelines: timelines, drafts: cachedDrafts()
        )
    }

    /// A round trip the connection tile would show as it shows now (`LinkQuality`: whole
    /// milliseconds, the same bars) changes nothing: a heartbeat every two seconds never
    /// invalidates what reads it for nothing (FEEL2).
    public func apply(latency: Duration?) {
        let shown = connection == .connected ? latency : nil
        guard shown.map(LinkQuality.init) != self.latency.map(LinkQuality.init) else { return }
        probe?.noteWrite(.latency)
        self.latency = shown
    }
}
