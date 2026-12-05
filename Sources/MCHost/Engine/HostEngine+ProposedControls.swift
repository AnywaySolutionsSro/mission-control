import Foundation
import MCProtocol

/// A supervisor's session control card pressed on a client (`recordProposalControl`). The
/// supervisor claims the message once (`SupervisorService.claimControl`); only the claiming
/// request runs the control, and it runs it as the control's own client request through
/// `handle`, so the presence check, `driveRefusal` and every other check apply as for that
/// request. A second press, from any client, is refused and runs nothing. A project thread's card
/// naming a session of another project is refused at the click, as the tool refused it at the
/// proposal; the panel's cards may name any project's session. A control the checks
/// refuse gives its claim back, so the card is not left reading "Sent".
extension HostEngine {
    /// `perform` runs the claimed request; nil (always, outside tests) is `handle`.
    func runProposedControl(
        _ messageId: UUID, projectPath: String, carrying carried: ClaimedControl.Carried = ClaimedControl.Carried(),
        client: ClientOutbox?,
        perform: (@Sendable (ClientMessage) async -> [ServerMessage])? = nil
    ) async -> [ServerMessage] {
        guard let supervisor else { return [.error("supervisor not available")] }
        let claimed: ClaimedControl
        switch await supervisor.claimControl(messageId, projectPath: projectPath) {
        case .success(let claim): claimed = claim
        case .failure(let refusal): return [.error(refusal.reason)]
        }
        // As a proposed message's: a session of another project is refused at the click too (Z3 M5).
        // The panel's cards may name a session of any project, as its tool lets them.
        guard projectPath == SupervisorService.globalKey || ((try? session(claimed.sessionId)) ?? nil)?.projectPath == projectPath else {
            await supervisor.releaseControl(messageId, projectPath: projectPath)
            return [.error(Self.replyOtherProject)]
        }
        let replies: [ServerMessage]
        if let perform {
            replies = await perform(claimed.request(carried))
        } else {
            replies = await handle(claimed.request(carried), client: client)
        }
        if replies.contains(where: Self.isRefusal) {
            await supervisor.releaseControl(messageId, projectPath: projectPath)
        }
        return replies
    }

    static func isRefusal(_ reply: ServerMessage) -> Bool {
        switch reply {
        case .error, .failure: true
        default: false
        }
    }
}

/// A proposed message sent from its card (`sendProposedReply`): claimed once by the supervisor
/// (`SupervisorService.claimReply`), against other clicks and a standing grant, then sent as the
/// client's own `sendText` through `handle`, with every check of that request. A session of
/// another project, or a send the checks refuse, gives the claim back.
extension HostEngine {
    static let replyOtherProject = "that session is not in this project"

    /// A laptop's `proof` is for the text as a message to the claimed session
    /// (`PresenceStatement.message`), needed when that text needs one (`TextPresence`).
    func runProposedReply(
        _ messageId: UUID, projectPath: String, shownText: String, proof: PresenceProof? = nil, client: ClientOutbox?
    ) async -> [ServerMessage] {
        guard let supervisor else { return [.error("supervisor not available")] }
        let claimed: ClaimedReply
        switch await supervisor.claimReply(messageId, projectPath: projectPath, shownText: shownText) {
        case .success(let claim): claimed = claim
        case .failure(let refusal): return [.error(refusal.reason)]
        }
        guard ((try? session(claimed.sessionId)) ?? nil)?.projectPath == projectPath else {
            await supervisor.releaseReply(messageId, projectPath: projectPath)
            return [.error(Self.replyOtherProject)]
        }
        let replies = await handle(.sendText(sessionId: claimed.sessionId, text: claimed.text, proof: proof), client: client)
        if replies.contains(where: Self.isRefusal) {
            await supervisor.releaseReply(messageId, projectPath: projectPath)
        }
        return replies
    }
}
