import Foundation
import MCProtocol

/// The doctor's config change card (spec §15.4). Apply and Undo send only the message id:
/// the host applies the change it stored with that message, never anything the client
/// holds. From a laptop with an approval key each is signed first (Touch ID).
extension AppModel {
    static let configChangeReason = "change the agents' config on the Studio"

    /// What the host last said of the change of message `messageId`; nil before it said anything.
    func configChangeState(_ messageId: UUID) -> ConfigChangeState? {
        supervisorPanel.configChanges[messageId]
    }

    /// Whether a click would reach the host now.
    var canChangeConfig: Bool {
        connection == .connected
    }

    /// Whether the click is signed (a laptop with an approval key): the card says so.
    var configChangeNeedsPresence: Bool {
        presenceSigner?.hasKey == true
    }

    func applyConfigChange(messageId: UUID) {
        guard canChangeConfig, configChangeState(messageId) == nil, let proposal = configChangeProposal(messageId) else { return }
        let statement = PresenceStatement.configChange(messageId: messageId, undo: false, newHashes: proposal.newHashes)
        sendProven(statement, reason: Self.configChangeReason) { proof in
            .applyConfigChange(messageId: messageId, proof: proof)
        }
    }

    func undoConfigChange(messageId: UUID) {
        guard canChangeConfig, configChangeState(messageId) == .applied, let proposal = configChangeProposal(messageId) else { return }
        let statement = PresenceStatement.configChange(messageId: messageId, undo: true, newHashes: proposal.newHashes)
        sendProven(statement, reason: Self.configChangeReason) { proof in
            .undoConfigChange(messageId: messageId, proof: proof)
        }
    }

    /// The change of the panel's message `messageId`, as the card shows it.
    func configChangeProposal(_ messageId: UUID) -> ConfigChangeProposalModel? {
        supervisorPanel.thread.first { $0.id == messageId }?.actions.configChange
    }
}
