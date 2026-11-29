import Foundation
import MCProtocol

/// The doctor's cards in the supervisor panel. A hook test (spec §15.3) runs the user's own
/// hook on the Studio: the click sends only the message's id, with a proof (from a Mac with an
/// approval key) that signs the command, file and sample the card showed; the host runs what
/// it stored with that message, once.
extension AppModel {
    static let hookTestReason = "run your hook on the Studio"

    /// Whether a hook test card's button may send: connected, its command and sample shown
    /// faithfully, not run by the host and not waiting for it.
    func canRunHookTest(messageId: UUID, proposal: HookTestProposalModel) -> Bool {
        connection == .connected && proposal.intact && !proposal.ran && !isRunningHookTest(messageId)
    }

    /// This client sent it, and the host has not answered with its result or a refusal yet.
    func isRunningHookTest(_ messageId: UUID) -> Bool {
        supervisorPanel.hookTestsRunning.contains(messageId)
    }

    /// "Run test and continue": sends `runHookTest` once. The card calls it only once its
    /// texts are all shown (`FullTextGate`); a declined Touch ID sends nothing and the card
    /// stays as it was. Only the host's `started` makes the card say it ran.
    func runHookTest(messageId: UUID, proposal: HookTestProposalModel) {
        guard canRunHookTest(messageId: messageId, proposal: proposal) else { return }
        sendProven(proposal.statement(messageId: messageId), reason: Self.hookTestReason) { [weak self] proof in
            self?.supervisorPanel.hookTestsRunning.insert(messageId)
            return .runHookTest(messageId: messageId, proof: proof)
        }
    }
}
