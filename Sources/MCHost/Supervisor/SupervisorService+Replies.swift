import Foundation
import MCProtocol

/// A message the supervisor proposed for a session (`ThreadAction.replyToSession`), sent from
/// its card (`ClientMessage.sendProposedReply`) or under a standing grant (`claimGranted`). Both
/// claim the message first, on this actor and without a suspension, by recording its start
/// (`SupervisorStore.ProposalKind.reply`): of a click and a grant, or two clicks, exactly one
/// claims and sends; the other is refused (`replyAlreadySent`) and sends nothing. A send the
/// engine refuses gives its claim back (`releaseReply`).
extension SupervisorService {
    static let replyAlreadySent = "that message was already sent"
    static let unknownReply = "unknown proposed message"
    static let replyChanged = "that message differs from the one proposed; send it from its card"

    /// Claims the proposed message `messageId` of `projectPath`'s thread for a click that showed
    /// `shownText`: it must be a supervisor's message to a session, not sent yet, whose stored
    /// text is exactly the text shown. Pushes the message with its mark to the thread's clients.
    func claimReply(_ messageId: UUID, projectPath: String, shownText: String) -> Result<ClaimedReply, ToolRefusal> {
        do {
            guard projectPath != Self.globalKey, let message = try ledger.message(id: messageId, projectPath: projectPath),
                  message.role == .supervisor, case .replyToSession(let sessionId, let text)? = message.action
            else { return .failure(ToolRefusal(Self.unknownReply)) }
            guard message.started == nil else { return .failure(ToolRefusal(Self.replyAlreadySent)) }
            guard text.utf8.elementsEqual(shownText.utf8) else { return .failure(ToolRefusal(Self.replyChanged)) }
            let start = ProposalStart(sessionId: sessionId, at: clock())
            try ledger.recordStart(messageId, kind: .reply, projectPath: projectPath, sessionId: sessionId, at: start.at)
            broadcast(.threadMessage(message.with(started: start)), to: projectPath)
            return .success(ClaimedReply(sessionId: sessionId, text: text))
        } catch {
            log("supervisor: claiming a proposed message failed: \(error)")
            return .failure(ToolRefusal(HostErrorText.storeFailure))
        }
    }

    /// Gives back a click's claim after the engine refused its send: the mark goes, and the
    /// message is pushed without it.
    func releaseReply(_ messageId: UUID, projectPath: String) {
        do {
            try ledger.removeStart(messageId, kind: .reply, projectPath: projectPath)
            if let message = try ledger.message(id: messageId, projectPath: projectPath) {
                broadcast(.threadMessage(message), to: projectPath)
            }
        } catch {
            log("supervisor: releasing a proposed message failed: \(error)")
        }
    }
}

/// A proposed message one click claimed: what the engine sends for it.
struct ClaimedReply: Sendable, Equatable {
    let sessionId: String
    let text: String
}
