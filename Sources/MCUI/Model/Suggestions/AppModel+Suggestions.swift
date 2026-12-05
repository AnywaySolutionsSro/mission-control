import Foundation
import MCProtocol

/// The suggestions feed (spec §17.3, §17.4): Home's whole feed, a project page's own items,
/// the keys and buttons that act on a row, and the mutes Settings lists. Every message here
/// is the user's key or click; an update and Software Update are signed with Touch ID on a
/// laptop that has an approval key.
extension AppModel {
    static let suggestionUpdateReason = "update a package on the Studio"
    static let softwareUpdateReason = "open Software Update on the Studio"

    /// Gives the feed what it opens (the Doctor, an idea, the clean-up), the pasteboard, the
    /// clock, and the window's keyboard for when its last row leaves.
    func wireSuggestions() {
        wire(suggestions)
        suggestions.copy = SuggestionPasteboard(pasteboard: .general).write
    }

    private func wire(_ feed: SuggestionsStore) {
        feed.open = { [weak self] row in self?.openSuggestion(row) }
        feed.onKeyboardLeft = { [weak self] in self?.blurToken += 1 }
        feed.clock = clock
    }

    /// An update's progress, to whichever feed shows its row.
    func applySuggestionProgress(id: String, state: UpdateState, logTail: String) {
        suggestions.applyProgress(id: id, state: state, logTail: logTail)
        projectFeed?.applyProgress(id: id, state: state, logTail: logTail)
    }

    /// The clock's tick: updates sent and never answered are let go, and an idea "Open Idea"
    /// waits for stops waiting when its page's ideas did not come in time.
    func suggestionsTick() {
        suggestions.expireStarts()
        projectFeed?.expireStarts()
        projectPage?.expireReveal(now: clock())
    }

    /// The open project page's feed, while it is about that page's project.
    public var projectFeed: SuggestionsStore? {
        guard let page = projectPage, let feed = suggestions.project, feed.projectPath == page.projectPath else { return nil }
        return feed
    }

    // MARK: Host messages

    /// The project's items from its state: its environment problems (its ideas have their
    /// own cards on the page). Another project's state is ignored.
    func applyProjectSuggestions(_ state: ProjectSupervisorState) {
        guard let page = projectPage, page.projectPath == state.projectPath else { return }
        let feed = projectFeed ?? makeProjectFeed(page.projectPath)
        let items = state.suggestions.filter { $0.kind != .idea && $0.projectPath == page.projectPath }
        feed.apply(items: items, more: 0, mutes: [])
    }

    private func makeProjectFeed(_ path: String) -> SuggestionsStore {
        let feed = SuggestionsStore(projectPath: path)
        wire(feed)
        feed.copy = suggestions.copy
        suggestions.project = feed
        return feed
    }

    /// A refusal answering one of the feed's requests (`request` nil: an older host's text).
    func suggestionRequestFailed(_ request: String?, message: String) {
        suggestions.requestFailed(request, message: message)
        projectFeed?.requestFailed(request, message: message)
    }

    /// The app's window and notifications follow the whole feed from now on: asked for now
    /// when the link is up, and again each time it comes back.
    public func followSuggestions() {
        suggestions.isFollowed = true
        if connection == .connected {
            onSend(.openSuggestions)
        }
    }

    /// The link is back: the whole feed is asked for again (the host sends it on change after).
    func resubscribeSuggestions() {
        guard suggestions.isFollowed else { return }
        onSend(.openSuggestions)
    }

    func suggestionsLinkLost() {
        suggestions.linkLost()
        suggestions.project?.linkLost()
    }

    // MARK: Keys and clicks

    /// A key while `store`'s list has the keyboard. Moving always works; anything that sends
    /// waits for the link.
    public func handleSuggestionKey(_ key: SuggestionKey, in store: SuggestionsStore) {
        switch key {
        case .up, .down:
            _ = store.key(key)
        default:
            guard connection == .connected, let message = store.key(key) else { return }
            send(suggestion: message, from: store)
        }
    }

    /// A row's button: the same as Return on it.
    public func actOnSuggestion(_ id: String, in store: SuggestionsStore) {
        store.select(id)
        handleSuggestionKey(.act, in: store)
    }

    /// The row's Dismiss, Snooze or Return, by click.
    public func suggestionKey(_ key: SuggestionKey, on id: String, in store: SuggestionsStore) {
        store.select(id)
        handleSuggestionKey(key, in: store)
    }

    /// A swipe to the left: the row leaves at once with an Undo toast, and the dismissal (the
    /// message its menu's Dismiss sends) goes when the toast does. A row the host no longer has
    /// (one kept for its result) just leaves, as Dismiss does. Nothing while the link is down.
    public func swipeDismissSuggestion(_ id: String, in store: SuggestionsStore) {
        guard connection == .connected else { return }
        guard store.holdDismiss(id) else { return suggestionKey(.dismiss, on: id, in: store) }
        showUndoToast(
            Self.suggestionDismissedMessage,
            // The store is held as long as the toast: a project page's feed replaced meanwhile
            // still sends the dismissal the user made.
            commit: { [weak self] in self?.sendSuggestionDismissal(id, from: store) },
            undo: { store.releaseDismiss(id) })
    }

    /// The toast went: sent now, or the row comes back when the Studio is out of reach.
    func sendSuggestionDismissal(_ id: String, from store: SuggestionsStore) {
        guard connection == .connected else {
            store.releaseDismiss(id)
            showToast(.error, Self.suggestionNotDismissedMessage)
            return
        }
        if let message = store.commitDismiss(id) {
            onSend(message)
        }
    }

    static let suggestionDismissedMessage = "Suggestion dismissed"
    static let suggestionNotDismissedMessage = "Not connected to the Studio: the suggestion was not dismissed."

    /// "Don't suggest this again" (the row's subject) or for its whole kind.
    public func muteSuggestion(_ row: SuggestionRowModel, wholeKind: Bool, in store: SuggestionsStore) {
        guard connection == .connected, let message = store.mute(row, wholeKind: wholeKind) else { return }
        onSend(message)
    }

    /// Settings: a mute undone; its items come back with the next feed.
    public func unmuteSuggestions(_ mute: SuggestionMute) {
        guard connection == .connected else { return }
        onSend(.muteSuggestions(kind: mute.kind, subject: mute.subject, muted: false))
    }

    /// Escape in the feed: a shown command goes away first, then the window takes the keyboard.
    public func leaveSuggestions(_ store: SuggestionsStore) {
        guard !store.disarm() else { return }
        blurToken += 1
    }

    /// A notification's click: Home, on that row.
    public func showSuggestion(_ id: String) {
        show(.home)
        suggestions.select(id)
        if suggestions.selection == id {
            suggestions.takeKeyboard()
        }
    }

    // MARK: Sending

    private func send(suggestion message: ClientMessage, from store: SuggestionsStore) {
        switch message {
        case .runSuggestedUpdate(let id, let facts, _):
            prove(.runUpdate(suggestionId: id, facts: facts), reason: Self.suggestionUpdateReason,
                  declined: { [weak store] in store?.cancelStart(id) }) { [weak self, weak store] proof in
                store?.noteSent(id)
                self?.onSend(.runSuggestedUpdate(id: id, facts: facts, proof: proof))
            }
        case .openSoftwareUpdate:
            sendProven(.openSoftwareUpdate, reason: Self.softwareUpdateReason,
                       declined: { [weak store] in store?.cancelSoftwareUpdate() }) { .openSoftwareUpdate(proof: $0) }
        case .updateAgent(let agent, let facts, _):
            guard agents.updates[agent]?.phase != .started else { return }
            agents.markUpdating(agent)
            // Signed like Settings' Update (ZF1), bound to the card's facts.
            sendProven(.updateAgent(agent: agent, facts: facts), reason: Self.updateReason, declined: { [self] in
                agents.cancelUpdating(agent)
            }) { .updateAgent(agent: agent, facts: facts, proof: $0) }
        default:
            onSend(message)
        }
    }

    /// What a row opens here: nothing is sent until the user does it there.
    func openSuggestion(_ row: SuggestionRowModel) {
        switch row.action {
        case .doctor(let prompt):
            setSupervisorDoctor(true)
            supervisorPanel.draft = prompt
            if !isSupervisorDocked {
                openSupervisorPanel()
            }
            supervisorPanel.isFocused = true
        case .idea(let id):
            if let path = row.projectPath {
                openIdea(id, projectPath: path)
            }
        case .cleanup:
            show(.home)
            if housekeeping.card == nil {
                scanLeftovers()
            }
        default:
            break
        }
    }
}
