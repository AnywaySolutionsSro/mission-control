import Foundation
import MCProtocol

/// The session view's model: which timeline is watched, the host's answers, the composer.
extension AppModel {
    /// Timelines kept in memory, the watched one included (least recently watched go first).
    public static let timelineCacheSize = 4
    /// How the host's errors about watching start (today: "timeline not available").
    /// `ServerMessage.error` names no session; see `applyTimelineError`.
    static let timelineErrorPrefix = "timeline "

    /// The selected session's timeline, if it was watched.
    public var selectedTimeline: TimelineStore? {
        selection.sessionId.flatMap { timelines[$0] }
    }

    /// The session the session view shows: the selected one, or a removed one whose ended
    /// conversation is still open.
    public var shownSession: SessionRowModel? {
        selectedSession ?? selection.sessionId.flatMap { endedSessions[$0] }
    }

    /// The selected session's composer text (empty without a selection).
    public var composerDraft: String {
        get { selection.sessionId.map(composerDraft(for:)) ?? "" }
        set {
            guard let id = selection.sessionId else { return }
            setComposerDraft(newValue, for: id)
        }
    }

    // MARK: Watching

    /// The one session whose timeline should stream: the selected, live session, while the
    /// sessions area shows its conversation (no project page over it, and not handed to a
    /// terminal) and the host is connected.
    var watchTarget: String? {
        guard connection == .connected, isShowingSession,
              let id = selection.sessionId, let session = liveSession(id), session.drive != .terminal else { return nil }
        return id
    }

    /// The single place that starts and stops watching. Called whenever the selection, the
    /// pane, the connection or the sessions change; does nothing while the target holds.
    /// The host forgets watches with the connection, so a reconnect watches again, from
    /// the newest item held (`after`).
    func syncWatch() {
        dropLeftEndedTimelines()
        let target = watchTarget
        guard target != watchedSessionId else { return }
        // What the frame still holds belongs to the session being left.
        flushTimeline()
        if let old = watchedSessionId {
            timelineFlow.idleSince[old] = clock()
            if connection == .connected {
                onSend(.unwatchTimeline(sessionId: old))
            }
            if let store = timelines[old], store.state == .loading {
                store.state = .idle
            }
        }
        watchedSessionId = target
        link.windowFloors = [:]
        guard let target else { return }
        let store = timeline(for: target)
        if store.state != .ready {
            store.state = .loading
        }
        onSend(.watchTimeline(sessionId: target, after: store.lastId))
    }

    /// The session's store, created if needed, marked most recently used; evicts the least
    /// recently watched beyond `timelineCacheSize`.
    func timeline(for id: String) -> TimelineStore {
        timelineOrder.removeAll { $0 == id }
        timelineOrder.append(id)
        if let store = timelines[id] {
            return store
        }
        let store = TimelineStore(sessionId: id)
        store.onReloadEarlier = { [weak self] in self?.reloadTimeline(id) ?? false }
        timelines[id] = store
        while timelineOrder.count > Self.timelineCacheSize {
            let evicted = timelineOrder.removeFirst()
            timelines[evicted] = nil
            endedSessions[evicted] = nil
        }
        return store
    }

    /// An ended conversation is kept only while it is shown.
    private func dropLeftEndedTimelines() {
        let shown = selection.area == .sessions ? selection.sessionId : nil
        for id in endedSessions.keys where id != shown {
            endedSessions[id] = nil
            timelines[id] = nil
            timelineOrder.removeAll { $0 == id }
        }
    }

    /// After the sessions change: a removed session's timeline ends (read-only, kept while
    /// shown), one that came back is live again, and drafts of removed sessions go.
    func reconcileTimelines() {
        let live = Set(sessions.map(\.id))
        for (id, store) in timelines {
            if live.contains(id) {
                if store.state == .ended {
                    store.state = .idle
                    endedSessions[id] = nil
                }
            } else if store.state != .ended {
                store.markEnded()
                endedSessions[id] = allSessionRows.first { $0.id == id }
                // Its composer left the window without resigning: the keys come back (R2 I-7),
                // and its `@` picker (only ever the shown session's) closes with the keyboard.
                if id == selection.sessionId { isComposerFocused = false }
            }
        }
        reconcileDrafts(live: live)
        reconcileSentInputs()
        reconcileModes(live: live)
        reconcileCommands(live: live)
        attachments.prune(keeping: live)
    }

    // MARK: Host answers

    /// Items for the watched session; anything else (a late answer for a session no longer
    /// watched) is dropped, it is fetched again with `after` on the next watch.
    ///
    /// The window turns the gate on (`coalesceTimelineFrames`). While it is on, the store sees at most one batch
    /// per frame (spec §8a.2). A batch arriving a frame or more after the last one is applied
    /// at once. Later ones in the same frame are held, a newer item replacing a held one with
    /// its id, and applied together when the frame ends. A reset drops what is held (it
    /// carries everything) and is applied at once. Nothing held is lost: leaving the session
    /// applies it first (`syncWatch`).
    func applyTimeline(sessionId: String, items: [TimelineItem], reset: Bool) {
        guard sessionId == watchedSessionId, let store = timelines[sessionId] else { return }
        if reset { store.appends.reset() }
        store.appends.note(items)
        gateTimeline(items, reset: reset)
    }

    /// The frame gate of `applyTimeline`, for the watched session.
    private func gateTimeline(_ items: [TimelineItem], reset: Bool) {
        let flow = timelineFlow
        let now = clock()
        if reset {
            _ = flow.coalescer.flush(at: now)
            return commitTimeline(items, reset: true)
        }
        guard flow.isCoalescing, !flow.coalescer.passes(at: now) else {
            return commitTimeline(items, reset: false)
        }
        for item in items {
            flow.coalescer.push(item, at: now)
        }
        guard flow.coalescer.count < TimelineStore.Limits.items else { return flushTimeline() }
        scheduleTimelineFlush(at: now)
    }

    /// More text for an item of the watched conversation (spec §8a.7). It becomes the whole
    /// item and goes the way of any other, through the frame gate. When the offset does not match
    /// the text held (an append was missed), the conversation is asked for again from the
    /// item before it, and further appends to that item are dropped until it comes back.
    func applyTimelineAppend(sessionId: String, itemId: String, offset: Int, text: String) {
        guard sessionId == watchedSessionId, let store = timelines[sessionId] else { return }
        switch store.appends.apply(itemId: itemId, offset: offset, text: text) {
        case .item(let item):
            // `apply` has noted the item already.
            gateTimeline([item], reset: false)
        case .mismatch:
            onSend(.watchTimeline(sessionId: sessionId, after: store.appends.id(before: itemId)))
        case .ignored:
            return
        }
    }

    /// A window draws this model: from now on the watched conversation gets at most one
    /// batch per frame. Without it (tests, a headless host) every batch is applied at once.
    public func coalesceTimelineFrames() {
        timelineFlow.isCoalescing = true
    }

    /// Asks for one hand-out when the open frame ends, unless one is already asked for. The
    /// wait is never over one frame, whatever the model's clock does: the timer that ends
    /// the frame runs on real time.
    private func scheduleTimelineFlush(at now: Date) {
        let flow = timelineFlow
        guard !flow.isScheduled, let delay = flow.coalescer.delay(at: now) else { return }
        flow.isScheduled = true
        flow.schedule(delay) { [weak self] in
            flow.isScheduled = false
            self?.flushTimeline()
        }
    }

    /// Applies what the frame holds, now.
    func flushTimeline() {
        let items = timelineFlow.coalescer.flush(at: clock())
        guard !items.isEmpty else { return }
        commitTimeline(items, reset: false)
    }

    /// Hands one batch to the watched session's store, and drops a rewind question the
    /// conversation has moved past.
    private func commitTimeline(_ items: [TimelineItem], reset: Bool) {
        guard let sessionId = watchedSessionId, let store = timelines[sessionId] else { return }
        timelineFlow.noteApplied()
        probe?.noteTimelineUpdate()
        probe?.noteWrite(.timelineApply)
        FeelSignpost.interval("timeline.apply") {
            if reset {
                let keepsPlace = store.isReloadingEarlier
                let shown = store.visibleRows.count - store.echoIds.count
                store.replaceAll(items)
                // Rows the user asked for above the window: the reading position stays. A
                // reset (a resync after a reconnect) never pulls a reader down: only a
                // list that follows starts again at the bottom.
                if !keepsPlace, store.follower.isFollowing {
                    _ = store.follower.jumpToBottom()
                } else if !keepsPlace {
                    // The host sends a long conversation in chunks: the floor holds until
                    // the rest has come (`keepWindow`).
                    link.windowFloors[sessionId] = shown
                    keepWindow(of: store, in: sessionId)
                }
                seedPromptHistory(from: items, in: sessionId)
            } else {
                store.merge(items)
                _ = store.follower.received(newCount: store.lastBatchCount, isNearBottom: false, userInteracting: false)
                keepWindow(of: store, in: sessionId)
            }
            noteShown(items, in: sessionId, reset: reset)
        }
        // Here and nowhere else: a batch applied at the frame's end moves the conversation on
        // like one applied at once.
        dropStaleRewind()
    }

    /// After a reset while the user reads, the window is kept at least as wide as it was
    /// (`LinkMemory.windowFloors`), also while the rest of the conversation arrives, so the
    /// row being read is still drawn and the list keeps its place. Grows by whole windows
    /// over rows already held; never asks the host for more. The floor goes once it is
    /// met, once the list follows the newest row again, or with the watch.
    private func keepWindow(of store: TimelineStore, in sessionId: String) {
        guard let floor = link.windowFloors[sessionId] else { return }
        guard !store.follower.isFollowing else {
            link.windowFloors[sessionId] = nil
            return
        }
        while store.visibleRows.count - store.echoIds.count < floor, store.rowCount > store.visibleRows.count {
            store.showEarlier()
        }
        if store.visibleRows.count - store.echoIds.count >= floor {
            link.windowFloors[sessionId] = nil
        }
    }

    // MARK: Memory

    /// Once per tick (spec §8a.2). A session neither shown nor watched for
    /// `FeelBudget.idleTimeline` keeps only its last window; any conversation over
    /// `FeelBudget.clientBytesPerSession` has its oldest rows set aside.
    func trimTimelines() {
        let flow = timelineFlow
        let now = clock()
        let shown = selection.area == .sessions ? selection.sessionId : nil
        flow.idleSince = flow.idleSince.filter { timelines[$0.key] != nil }
        for (id, store) in timelines {
            if id == watchedSessionId || id == shown {
                flow.idleSince[id] = nil
            } else if let since = flow.idleSince[id] {
                if now.timeIntervalSince(since) >= FeelBudget.idleTimeline.timeInterval {
                    store.keepLastWindow()
                }
            } else {
                flow.idleSince[id] = now
            }
            store.shrink(toBytes: FeelBudget.clientBytesPerSession)
        }
    }

    static let reloadNeedsLinkMessage = "Earlier messages load when the Studio is connected."

    /// "Show earlier" on rows set aside: the host sends the whole conversation again. Only
    /// for the watched session, while connected; otherwise it says why nothing loads, and
    /// returns false.
    func reloadTimeline(_ sessionId: String) -> Bool {
        guard sessionId == watchedSessionId, connection == .connected else {
            showToast(.info, Self.reloadNeedsLinkMessage)
            return false
        }
        onSend(.watchTimeline(sessionId: sessionId, after: nil))
        return true
    }

    /// A conversation kept from the last time the host was reachable, shown while it is away
    /// (`restore`). The next watch asks for what came after its newest item.
    func restoreTimeline(sessionId: String, items: [TimelineItem]) {
        let store = timeline(for: sessionId)
        store.replaceAll(items)
        store.state = .ready
        _ = store.follower.jumpToBottom()
        seedPromptHistory(from: items, in: sessionId)
    }

    /// The host answers a watch it cannot serve with `.error("timeline …")`, which names no
    /// session. It is matched to the watched session while that one still waits for its
    /// first answer (only one watch is ever outstanding); then the store is unavailable.
    /// Timeline errors never become toasts (the session view shows the state), including
    /// those answering an unwatch. Returns true when `text` was a timeline error.
    func applyTimelineError(_ text: String) -> Bool {
        guard text.hasPrefix(Self.timelineErrorPrefix) else { return false }
        if let id = watchedSessionId, let store = timelines[id], store.state == .loading {
            store.markUnavailable(text)
        }
        return true
    }

    /// The host's structured error answering a watch or unwatch of `sessionId`: that
    /// session's store, while it waits for its first answer, becomes unavailable. Never a toast.
    func applyTimelineError(sessionId: String?, _ text: String) {
        guard let sessionId, let store = timelines[sessionId], store.state == .loading else { return }
        store.markUnavailable(text)
    }

    /// A Codex session has no conversation until its first hook has told the host where
    /// its rollout is. An update of the watched session is the sign to ask again.
    func retryUnavailableTimeline(for session: SessionInfo) {
        guard session.agent == .codex, session.id == watchedSessionId, connection == .connected,
              let store = timelines[session.id], case .unavailable = store.state else { return }
        store.state = .loading
        onSend(.watchTimeline(sessionId: session.id, after: nil))
    }
}
