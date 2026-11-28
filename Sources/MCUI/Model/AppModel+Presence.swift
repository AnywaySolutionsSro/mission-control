import Foundation
import MCProtocol

/// Requests the host applies from a laptop only with a presence proof (W4-SEC2): approving
/// a dangerous request, starting or resuming a session that does not ask, and trusting a
/// folder. With an approval key on this Mac each is signed first (Touch ID); without one it
/// goes as it is, and a host that wants a proof refuses it with a message.
extension AppModel {
    static let presenceRefusedMessage = "Not sent: confirming it with Touch ID is required."
    static let startReason = "start a session that does not ask before acting"
    static let trustReason = "trust this folder"

    /// Whether an approval of `record` is signed (and so replaces the app lock's prompt).
    func signsApproval(of record: DecisionRecord) -> Bool {
        guard let signer = presenceSigner, signer.hasKey else { return false }
        return record.question == nil && AppLock.isDangerous(record)
    }

    /// Sends `make(proof)`, signed when this Mac has a key; nothing when the person declined.
    func sendProven(
        _ statement: PresenceStatement, reason: String, _ make: @escaping @MainActor (PresenceProof?) -> ClientMessage
    ) {
        guard let signer = presenceSigner, signer.hasKey else {
            onSend(make(nil))
            return
        }
        Task {
            guard let proof = await signer.sign(statement, reason: reason) else {
                showToast(.error, Self.presenceRefusedMessage)
                return
            }
            onSend(make(proof))
        }
    }

    /// Starting in a mode that asks nothing (or accepts edits itself) is proven; `.rules` is not.
    func sendStart(
        projectPath: String, mode: PermissionMode, _ make: @escaping @MainActor (PresenceProof?) -> ClientMessage
    ) {
        guard mode != .rules else {
            onSend(make(nil))
            return
        }
        sendProven(.start(projectPath: projectPath, mode: mode), reason: Self.startReason, make)
    }
}
