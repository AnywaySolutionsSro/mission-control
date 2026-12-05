import Foundation
import MCCore
import MCProtocol

/// The host refused text from this Mac until Touch ID confirms it (`presenceRequired`, its
/// message opening with `TextPresence.refusalReason`): a message, a command's text, a proposed
/// message's send or a new session's prompt. Whatever rule fired on the Studio (a link in the
/// project that leads out included), this Mac asks once, with the exact text shown, and sends
/// the request again with the proof.
extension AppModel {
    /// True when `error` was such a refusal and is handled here.
    func proveText(_ error: HostError, subject: HostErrorSubject) -> Bool {
        guard error.code == .presenceRequired, error.message.hasPrefix(TextPresence.refusalReason) else { return false }
        let signs = presenceSigner?.hasKey == true
        if subject.answers(RequestName.sendText) { return proveMessage(subject, signs: signs) }
        guard signs else { return false }
        if subject.answers(RequestName.runCommand) { return proveCommand(subject) }
        if subject.answers(RequestName.sendProposedReply) { return proveReply(subject) }
        if subject.answers(RequestName.startSession) { return proveStart(subject) }
        return false
    }

    /// A message: signed and sent again under its own id; declined, or with no key on this Mac,
    /// its chip says it needs Touch ID.
    private func proveMessage(_ subject: HostErrorSubject, signs: Bool) -> Bool {
        guard let sessionId = subject.sessionId, let id = subject.itemId.flatMap(UUID.init(uuidString:)),
              let input = sentInputs.input(id, in: sessionId) else { return false }
        guard signs else {
            sentInputs = sentInputs.markingUnproven(id, in: sessionId)
            return true
        }
        let mentions = input.mentions.isEmpty ? nil : input.mentions
        sendProven(.message(sessionId: sessionId, text: input.text), reason: Self.textReason(input.text), declined: { [weak self] in
            guard let self else { return }
            sentInputs = sentInputs.markingUnproven(id, in: sessionId)
        }) { proof in
            .sendText(sessionId: sessionId, text: input.text, clientId: id, mentions: mentions, proof: proof)
        }
        return true
    }

    /// A command sent with a request id: signed for the whole command and sent again.
    private func proveCommand(_ subject: HostErrorSubject) -> Bool {
        guard let requestId = subject.requestId, let kept = wakeResends.removeValue(forKey: requestId),
              case .runCommand(let sessionId, let command, _, _) = kept.message, let text = TextPresence.text(of: command)
        else { return false }
        sendProven(.command(sessionId: sessionId, command: command), reason: Self.textReason(text)) { proof in
            .runCommand(sessionId: sessionId, command: command, proof: proof, requestId: requestId)
        }
        return true
    }

    /// A proposed message whose card is still on the page: signed for its session and text.
    private func proveReply(_ subject: HostErrorSubject) -> Bool {
        guard let id = subject.itemId.flatMap(UUID.init(uuidString:)), let page = projectPage,
              let reply = page.replyProposal(id) else { return false }
        sendReply(id, projectPath: page.projectPath, reply: (reply.sessionId, reply.text), signing: true)
        return true
    }

    /// The start this Mac last sent unsigned with a prompt, for the same folder.
    private func proveStart(_ subject: HostErrorSubject) -> Bool {
        guard let kept = textStartResend, kept.path == subject.path else { return false }
        textStartResend = nil
        sendProven(kept.statement, reason: Self.textReason(kept.prompt), declined: startDeclined, kept.make)
        return true
    }
}
