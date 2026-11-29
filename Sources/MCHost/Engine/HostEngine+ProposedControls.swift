import Foundation
import MCProtocol

/// A supervisor's session control card pressed on a client (`recordProposalControl`). The
/// supervisor claims the message once (`SupervisorService.claimControl`); only the claiming
/// request runs the control, and it runs it as the control's own client request through
/// `handle`, so the presence check, `driveRefusal` and every other check apply as for that
/// request. A second press, from any client, is refused and runs nothing. A control the checks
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

    private static func isRefusal(_ reply: ServerMessage) -> Bool {
        switch reply {
        case .error, .failure: true
        default: false
        }
    }
}
