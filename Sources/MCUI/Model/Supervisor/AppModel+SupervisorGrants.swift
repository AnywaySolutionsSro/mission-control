import Foundation
import MCProtocol

/// Standing grants on this client (assistant spec §7.3). Only the user gives one, on the grant
/// sheet: from a goal's row ("Let the Supervisor run this…") or a proposed grant's card, which
/// fills the sheet in. Giving it needs Touch ID or the Mac's password: with an approval key the
/// Touch ID prompt signs the grant (`PresenceStatement.giveGrant`), else this Mac authenticates
/// first and the Studio refuses a laptop's unsigned grant. Revoking needs nothing: ⌃⌘. revokes
/// every grant at once. A revoke asked for while the link is down is never dropped: it is
/// kept, said so, and sent the moment the link returns; meanwhile the chip says the grants it
/// shows may be out of date (`grantsAreStale`).
///
/// While grants are off on the host there is no sheet, no goal row entry and no ⌃⌘. hint.
extension AppModel {
    static let grantAuthenticationReason = "let the Supervisor act without asking each time"
    static let grantNeedsAuthentication = "Not given: confirming it with Touch ID or your password is required."

    /// The host serves grants and the link is up.
    public var hostServesGrants: Bool {
        connection == .connected && hostFeatures.contains(.grants)
    }

    /// Grants can be given and revoked here: the host serves them and has them switched on.
    public var grantsAvailable: Bool {
        hostServesGrants && grants.state.enabled
    }

    /// The grants the host says are live, the soonest to end first.
    public var liveGrants: [SupervisorGrant] {
        hostFeatures.contains(.grants) ? grants.live : []
    }

    /// Whether the host says a grant is live (⌃⌘., the chip and ⌘K's row), whatever this Mac's clock.
    public var hasLiveGrants: Bool {
        !liveGrants.isEmpty
    }

    /// A goal's title as the board shows it, cleaned; nil when this Mac's board does not hold it.
    public func goalTitle(_ id: UUID?) -> String? {
        id.flatMap { id in board.goals.first { $0.goal.id == id }?.goal.title }.map(InertActionModel.fact)
    }

    /// Whether the grants this client shows may be out of date: it has some, from a host that
    /// serves them, and the link is down, or is back but the host has not sent the grants
    /// again yet. The chip says so; a revoke waits for the link only.
    public var grantsAreStale: Bool {
        hasLiveGrants && (connection != .connected || !grants.isCurrent)
    }

    /// Keeps the pending revokes across launches in `memory`, and takes those an earlier
    /// launch left: they go to the Studio once the link is up.
    public func useRevokeMemory(_ memory: PendingRevokeMemory) {
        grants.use(memory)
        flushPendingRevokes()
    }

    /// Opens the grants on the host once per link, as soon as it announces them; a revoke asked
    /// for while the link was down goes first.
    func syncGrantsSubscription() {
        flushPendingRevokes()
        guard hostServesGrants, !grants.isOpenOnHost, sendAssistant(.openGrants) else { return }
        grants.isOpenOnHost = true
    }

    /// Sends the revokes kept while the link was down, oldest first, once the host serves grants.
    /// One kept for another Studio, or older than `PendingRevoke.maxAge`, is dropped unsent; one
    /// whose send fails stays for the next time.
    func flushPendingRevokes() {
        flushPendingRevokes { [weak self] in self?.sendAssistant($0) ?? false }
    }

    /// `flushPendingRevokes` through `send`, which says whether the request went.
    func flushPendingRevokes(through send: (ClientMessage) -> Bool) {
        guard hostServesGrants else { return }
        let now = clock()
        let host = grants.hostIdentity
        grants.keepPendingRevokes { revoke in
            guard revoke.isFor(host: host, at: now) else { return false }
            return !send(.revokeGrants(id: revoke.id, interruptSessions: revoke.interruptSessions))
        }
    }

    /// Which Studio this client talks to (its SSH target, or this Mac's own), so a revoke kept
    /// for one is never sent to another.
    public func useHostIdentity(_ identity: String) {
        grants.hostIdentity = identity
    }

    // MARK: The sheet

    /// "Let the Supervisor run this…" on a goal of a project.
    public func openGrantSheet(for goal: Goal) {
        guard grantsAvailable, let path = goal.projectPath, goal.status == .active else { return }
        grants.open(GrantSheetDraft(projectPath: path, goalId: goal.id, goalTitle: InertActionModel.fact(goal.title)))
    }

    static let grantGoalUnknown = "Open the project's board first: this grant names a goal this Mac doesn't show yet."

    /// A proposed grant's card: the sheet, filled in as proposed. A grant for a goal opens only
    /// once this Mac knows the goal's title, so the sheet always says which goal.
    public func openGrantSheet(proposed draft: GrantDraft) {
        guard grantsAvailable else { return }
        let title = goalTitle(draft.goalId)
        guard draft.goalId == nil || title != nil else { return showToast(.error, Self.grantGoalUnknown) }
        grants.open(GrantSheetDraft(proposed: draft, goalTitle: title))
    }

    public func updateGrantSheet(_ draft: GrantSheetDraft) {
        grants.update(draft)
    }

    public func closeGrantSheet() {
        grants.close()
    }

    /// "Give grant": after Touch ID or the Mac's password, the sheet's grant goes to the host.
    /// Nothing is sent when the person declines, or when this client cannot ask.
    public func giveGrant() {
        guard grantsAvailable, let draft = grants.sheet?.draft, grants.beginGiving() else { return }
        if let signer = presenceSigner, signer.hasKey {
            return prove(.giveGrant(draft), reason: Self.grantAuthenticationReason, declined: { [grants] in grants.refused() }) {
                [weak self] proof in self?.sendGrant(draft, proof: proof)
            }
        }
        guard let authenticator = grants.authenticator else {
            grants.refused()
            return showToast(.error, Self.grantNeedsAuthentication)
        }
        Task {
            guard await authenticator.authenticate(reason: Self.grantAuthenticationReason) else {
                grants.refused()
                return showToast(.error, Self.grantNeedsAuthentication)
            }
            sendGrant(draft, proof: nil)
        }
    }

    private func sendGrant(_ draft: GrantDraft, proof: PresenceProof?) {
        guard sendAssistant(.giveGrant(draft: draft, proof: proof)) else { return grants.refused() }
    }

    /// The host refused a grant: the sheet stays, with what the user chose.
    func grantRefused() {
        grants.refused()
    }

    // MARK: Revoking

    static let revokePending = "Not connected: the grants are not revoked yet. The revoke goes to the Studio the moment the link returns."

    /// ⌃⌘.: every grant ends at once. False (the key is not taken) while this client shows no
    /// grant. With the link down it is kept, as the ids of the grants shown at the press (so a
    /// grant given later is never touched), sent when the link returns, and said so.
    public func revokeAllGrants() -> Bool {
        guard hasLiveGrants else { return false }
        if hostServesGrants, sendAssistant(.revokeGrants(id: nil)) { return true }
        for grant in liveGrants { grants.queue(pending(grant.id, interruptSessions: false)) }
        showToast(.error, Self.revokePending)
        return true
    }

    /// One grant's Revoke; `interruptSessions` also interrupts the working sessions it covers.
    /// With the link down it is kept and sent when the link returns, and said so.
    public func revokeGrant(_ id: UUID, interruptSessions: Bool = false) {
        guard hostFeatures.contains(.grants) else { return }
        if hostServesGrants, sendAssistant(.revokeGrants(id: id, interruptSessions: interruptSessions)) { return }
        // Kept for the link's return and said so: a revoke never does nothing silently.
        grants.queue(pending(id, interruptSessions: interruptSessions))
        showToast(.error, Self.revokePending)
    }

    /// A revoke of grant `id` kept now, for this Studio.
    private func pending(_ id: UUID, interruptSessions: Bool) -> PendingRevoke {
        PendingRevoke(id: id, interruptSessions: interruptSessions, at: clock(), host: grants.hostIdentity ?? "")
    }

    /// Asks for the activity list (Settings › Supervisor › Activity).
    public func requestGrantActivity() {
        guard hostServesGrants else { return }
        sendAssistant(.auditEntries)
    }

    /// Whether `record` was carried out under a grant: its card reads "Done under your grant".
    public func doneUnderGrant(_ record: SupervisorProposal?) -> Bool {
        guard record?.state == .done, case .grant? = record?.doneBy else { return false }
        return true
    }

    /// The live session a grant started for `record`, for its card's End session; nil otherwise.
    public func grantSession(of record: SupervisorProposal?) -> SessionInfo? {
        guard doneUnderGrant(record), let id = record.flatMap({ grants.session(startedBy: $0.id) }) else { return nil }
        return sessions.first { $0.id == id }
    }

    /// End session on a card done under a grant: the first press asks ("End it now?"), the second ends it.
    public func endGrantSession(_ sessionId: String) {
        guard grants.endingSession == sessionId else { return grants.endingSession = sessionId }
        grants.endingSession = nil
        retire(sessionId: sessionId)
    }

    /// An activity row's "Show": the project's page, with the card of the proposal it carried out.
    public func showGrantActivity(_ row: GrantActivity) {
        openProject(row.grant.projectPath)
        if let message = row.messageId, let record = assistantCards.records[message] {
            focusCard(record.id, on: .project)
        }
    }

    /// Whether the session is the Supervisor's: a grant started it, or sent a message to it or
    /// controlled it. Its "by Supervisor" chip.
    public func startedByGrant(_ sessionId: String) -> Bool {
        hostFeatures.contains(.grants) && grants.startedByGrant(sessionId)
    }

    /// The messages of `store`'s conversation the user did not type, from a host that marks
    /// them (`HostFeature.messageAuthors`); none from an older host.
    public func messageAuthors(in store: TimelineStore) -> [String: MessageAuthor] {
        hostFeatures.contains(.messageAuthors) ? store.authors : [:]
    }
}
