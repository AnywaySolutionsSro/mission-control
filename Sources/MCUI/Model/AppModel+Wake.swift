import Foundation
import MCProtocol

/// Waking a wide-mode session from this Mac. The Studio refuses a message or a command that
/// would start the agent of a cold session whose mode lets it do more than `rules`
/// (`presenceRequired`). This Mac then asks for Touch ID once, sends `wakeSession` with the
/// proof, and sends the refused input again; input refused while the prompt is up waits and
/// goes with it. A declined prompt sends nothing.
extension AppModel {
    static let wakeReason = "wake a session that does not ask first"
    /// Recent commands kept for a wake (`wakeCommands`); past that they are forgotten.
    static let maxWakeCommands = 32

    func rememberForWake(_ command: SessionCommand, sessionId: String, requestId: UUID) {
        if wakeCommands.count >= Self.maxWakeCommands { wakeCommands.removeAll() }
        wakeCommands[requestId] = (sessionId, command)
    }

    /// True when the refusal is a wake this Mac signs: the refused input is known, the
    /// session's mode is wider than `rules`, and this Mac has a key.
    func proveWake(_ subject: HostErrorSubject) -> Bool {
        guard let sessionId = subject.sessionId, let message = refusedInput(subject, in: sessionId),
              let session = sessions.first(where: { $0.id == sessionId }),
              PermissionMode.rules.isNarrower(than: session.permissionMode),
              let signer = presenceSigner, signer.hasKey
        else { return false }
        if wakes[sessionId] != nil {
            wakes[sessionId, default: []].append(message)
            return true
        }
        wakes[sessionId] = [message]
        prove(.resume(sessionId: sessionId, mode: session.permissionMode), reason: Self.wakeReason, declined: { [self] in
            wakes[sessionId] = nil
        }) { [self] proof in
            let waiting = wakes.removeValue(forKey: sessionId) ?? []
            onSend(.wakeSession(sessionId: sessionId, proof: proof))
            waiting.forEach(onSend)
        }
        return true
    }

    /// The input a refusal names, as it was sent: a message by its client id, a command by its request id.
    private func refusedInput(_ subject: HostErrorSubject, in sessionId: String) -> ClientMessage? {
        if subject.answers(RequestName.sendText), let id = subject.itemId.flatMap(UUID.init(uuidString:)),
           let input = sentInputs.input(id, in: sessionId) {
            return .sendText(sessionId: sessionId, text: input.text, clientId: id, mentions: input.mentions.isEmpty ? nil : input.mentions)
        }
        if subject.answers(RequestName.runCommand), let id = subject.requestId, let sent = wakeCommands[id], sent.sessionId == sessionId {
            wakeCommands[id] = nil
            return .runCommand(sessionId: sessionId, command: sent.command, requestId: id)
        }
        return nil
    }
}
