import Foundation
import MCProtocol

/// Waking a wide-mode session from this Mac. The Studio refuses a message, a command, a
/// restart or a supervisor control claim that
/// would start the agent of a cold session whose mode lets it do more than `rules`
/// (`presenceRequired`). This Mac then asks for Touch ID once, sends `wakeSession` with the
/// proof, and sends the refused input again; input refused while the prompt is up waits and
/// goes with it. A declined prompt sends nothing.
extension AppModel {
    static let wakeReason = "wake a session that does not ask first"
    /// Recent requests kept for a wake (`wakeResends`); past that they are forgotten.
    static let maxWakeResends = 32

    /// Keeps `message` (a command, by its request id, or a control claim, by its message id)
    /// so that a refusal for a wake can send it again.
    func rememberForWake(_ message: ClientMessage, sessionId: String, id: UUID) {
        if wakeResends.count >= Self.maxWakeResends { wakeResends.removeAll() }
        wakeResends[id] = (sessionId, message)
    }

    /// True when the refusal is a wake this Mac signs: the refused input is known, the
    /// session's mode is wider than `rules`, and this Mac has a key.
    func proveWake(_ subject: HostErrorSubject) -> Bool {
        guard let (sessionId, message) = refusedInput(subject),
              let session = sessions.first(where: { $0.id == sessionId }),
              PermissionMode.rules.isNarrower(than: session.permissionMode),
              let signer = presenceSigner, signer.hasKey
        else { return false }
        // One wake per session: what is refused while it is asked waits behind it.
        if wakes[sessionId] != nil {
            wakes[sessionId]?.append(message)
            return true
        }
        wakes[sessionId] = [message]
        prove(.resume(sessionId: sessionId, mode: session.permissionMode), reason: Self.wakeReason, declined: { [self] in
            if let held = wakes.removeValue(forKey: sessionId) { dropHeld(held, in: sessionId) }
        }) { [self] proof in
            let waiting = wakes.removeValue(forKey: sessionId)
            onSend(.wakeSession(sessionId: sessionId, proof: proof))
            waiting?.forEach(onSend)
        }
        return true
    }

    /// The input a refusal names, as it was sent, and its session: a message by its client
    /// id, a restart by its session, a command by its request id, a control claim by its
    /// message id.
    private func refusedInput(_ subject: HostErrorSubject) -> (String, ClientMessage)? {
        if subject.answers(RequestName.sendText), let sessionId = subject.sessionId,
           let id = subject.itemId.flatMap(UUID.init(uuidString:)), let input = sentInputs.input(id, in: sessionId) {
            let message = ClientMessage.sendText(
                sessionId: sessionId, text: input.text, clientId: id, mentions: input.mentions.isEmpty ? nil : input.mentions)
            return (sessionId, message)
        }
        if subject.answers(RequestName.restartSession), let sessionId = subject.sessionId {
            return (sessionId, .restartSession(sessionId: sessionId))
        }
        let key = subject.answers(RequestName.runCommand) ? subject.requestId
            : subject.answers(RequestName.recordProposalControl) ? subject.itemId.flatMap(UUID.init(uuidString:)) : nil
        guard let key, let kept = wakeResends.removeValue(forKey: key) else { return nil }
        // A command's refusal names its session; it must be the one the command was sent to.
        guard subject.sessionId == nil || subject.sessionId == kept.sessionId else { return nil }
        return (kept.sessionId, kept.message)
    }

    /// A declined wake: the messages held for it are dropped, so the composer offers "Send
    /// again"; a held command or claim is only forgotten.
    private func dropHeld(_ held: [ClientMessage], in sessionId: String) {
        for case .sendText(_, _, let clientId?, _, _, _) in held {
            sentInputs = sentInputs.applying(.dropped, clientId: clientId, in: sessionId)
        }
    }
}
