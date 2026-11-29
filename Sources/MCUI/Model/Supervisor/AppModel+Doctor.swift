import Foundation
import MCProtocol

/// The doctor's cards in the supervisor panel. A hook test (spec §15.3) runs the user's own
/// hook on the Studio: the click sends only the message's id, signed from a Mac with an
/// approval key; the host runs what it stored with that message, once.
extension AppModel {
    static let hookTestReason = "run your hook on the Studio"

    /// Whether a hook test card's button may send: connected, its command and sample shown
    /// faithfully, and not run already (by the host's record or by this client).
    func canRunHookTest(messageId: UUID, proposal: HookTestProposalModel) -> Bool {
        connection == .connected && proposal.intact && !hasRunHookTest(messageId: messageId, proposal: proposal)
    }

    /// The host recorded it, or this client sent it.
    func hasRunHookTest(messageId: UUID, proposal: HookTestProposalModel) -> Bool {
        proposal.ran || supervisorPanel.hookTestsSent.contains(messageId)
    }

    /// "Run test and continue": sends `runHookTest` once. The card calls it only once its
    /// texts are all shown (`FullTextGate`); a declined Touch ID sends nothing and the card
    /// stays as it was.
    func runHookTest(messageId: UUID, proposal: HookTestProposalModel) {
        guard canRunHookTest(messageId: messageId, proposal: proposal) else { return }
        sendProven(.hookTest(messageId: messageId), reason: Self.hookTestReason) { [weak self] proof in
            self?.supervisorPanel.hookTestsSent.insert(messageId)
            return .runHookTest(messageId: messageId, proof: proof)
        }
    }
}
