import Foundation
import MCProtocol

/// What the open session shows: its conversation, or its raw terminal.
public enum SessionPane: String, CaseIterable, Sendable {
    case conversation, terminal
}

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

    /// `sessionId`'s composer text. The session view binds its editor to its own session
    /// through these, never through the selection: an editor reporting its text after the
    /// selection moved on (an input method committing as the view goes away) must not
    /// write into the next session's draft (W4-FIX bug 2).
    public func composerDraft(for sessionId: String) -> String {
        composerDrafts[sessionId] ?? ""
    }

    /// Keeps `text` as `sessionId`'s draft (empty clears it); a session that is gone takes none.
    public func setComposerDraft(_ text: String, for sessionId: String) {
        guard text.isEmpty || sessions.contains(where: { $0.id == sessionId }) else { return }
        composerDrafts[sessionId] = text.isEmpty ? nil : text
    }

    // MARK: Watching

    /// The one session whose timeline should stream: the selected, live session, while the
    /// sessions area shows its conversation (no project page over it) and the host is connected.
    var watchTarget: String? {
        guard connection == .connected, isShowingSession, sessionPane == .conversation,
              let id = selection.sessionId, sessions.contains(where: { $0.id == id }) else { return nil }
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
        if let old = watchedSessionId {
            if connection == .connected {
                onSend(.unwatchTimeline(sessionId: old))
            }
            if let store = timelines[old], store.state == .loading {
                store.state = .idle
            }
        }
        watchedSessionId = target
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
                // Its composer left the window without resigning: the keys come back (R2 I-7).
                if id == selection.sessionId { isComposerFocused = false }
            }
        }
        let drafts = composerDrafts.filter { live.contains($0.key) }
        if drafts.count != composerDrafts.count {
            composerDrafts = drafts
        }
        pruneQueuedMessages()
        attachments.prune(keeping: live)
    }

    // MARK: Host answers

    /// Items for the watched session; anything else (a late answer for a session no longer
    /// watched) is dropped, it is fetched again with `after` on the next watch.
    func applyTimeline(sessionId: String, items: [TimelineItem], reset: Bool) {
        guard sessionId == watchedSessionId, let store = timelines[sessionId] else { return }
        matchQueued(items, in: sessionId)
        if reset {
            store.replaceAll(items)
            _ = store.follower.jumpToBottom()
        } else {
            store.merge(items)
            _ = store.follower.received(newCount: store.lastBatchCount, isNearBottom: false, userInteracting: false)
        }
    }

    /// A conversation kept from the last time the host was reachable, shown while it is away
    /// (`restore`). The next watch asks for what came after its newest item.
    func restoreTimeline(sessionId: String, items: [TimelineItem]) {
        let store = timeline(for: sessionId)
        store.replaceAll(items)
        store.state = .ready
        _ = store.follower.jumpToBottom()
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

    /// A Codex session has no conversation until its first hook has told the host where
    /// its rollout is. An update of the watched session is the sign to ask again.
    func retryUnavailableTimeline(for session: SessionInfo) {
        guard session.agent == .codex, session.id == watchedSessionId, connection == .connected,
              let store = timelines[session.id], case .unavailable = store.state else { return }
        store.state = .loading
        onSend(.watchTimeline(sessionId: session.id, after: nil))
    }

    // MARK: Composer and pane

    /// Sends the selected session's draft and clears it; while the link is coming back it
    /// is queued and sent on reconnect (`sendText`). Refused (draft kept) when it is blank,
    /// the session is gone, or the host is unreachable for good.
    public func sendComposer() {
        guard canWriteToSession, let id = selection.sessionId,
              sessions.contains(where: { $0.id == id }) else { return }
        guard !attachments.hasAttachments(id) else { return sendComposerWithAttachments(id) }
        let text = (composerDrafts[id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        sendText(sessionId: id, text: text)
        composerDrafts[id] = nil
        conversationJumpedToLatest()
    }

    public func toggleSessionPane() {
        sessionPane = sessionPane == .conversation ? .terminal : .conversation
    }
}
