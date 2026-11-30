import Foundation
import MCProtocol

/// Standing grants on this client (assistant spec §7.3). Only the user gives one, on the grant
/// sheet: from a goal's row ("Let the Supervisor run this…") or a proposed grant's card, which
/// fills the sheet in. Giving it needs Touch ID or the Mac's password: with an approval key the
/// Touch ID prompt signs the grant (`PresenceStatement.giveGrant`), else this Mac authenticates
/// first and the Studio refuses a laptop's unsigned grant. Revoking needs nothing: ⌃⌘. revokes
/// every grant at once.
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

    /// Opens the grants on the host once per link, as soon as it announces them.
    func syncGrantsSubscription() {
        guard hostServesGrants, !grants.isOpenOnHost, sendAssistant(.openGrants) else { return }
        grants.isOpenOnHost = true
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

    /// ⌃⌘.: every grant ends at once. False (the key is not taken) while grants are not available.
    public func revokeAllGrants() -> Bool {
        guard hostServesGrants, hasLiveGrants else { return false }
        return sendAssistant(.revokeGrants(id: nil))
    }

    /// One grant's Revoke; `interruptSessions` also interrupts the working sessions it covers.
    public func revokeGrant(_ id: UUID, interruptSessions: Bool = false) {
        guard hostServesGrants else { return }
        sendAssistant(.revokeGrants(id: id, interruptSessions: interruptSessions))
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

    /// Whether a grant started this session: its "by Supervisor" chip.
    public func startedByGrant(_ sessionId: String) -> Bool {
        hostFeatures.contains(.grants) && grants.startedByGrant(sessionId)
    }
}
