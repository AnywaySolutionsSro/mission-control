import Foundation
import MCProtocol

/// What a standing grant may send (`GrantExecutor`): the engine side. It takes only four
/// requests and checks the session again at once before each, as the client's own checks
/// would at a click (S10: a grant skips the client's `controlAvailability`):
///
/// - a brief's start: Claude Code, in `plan` or `rules` mode, from one proposal record, with no
///   proof, batch or revision; then every check of a click's start applies (`handle`).
/// - a message to a session: plain text, to an idle session;
/// - an interrupt: of a working session;
/// - a compact: of an idle session.
///
/// A session's message or control is refused unless the session is listed, structured, its
/// agent runs, it is not paused, shows no trust question and waits on no approval or
/// question. A grant never answers any of those: no request here is a decision.
extension HostEngine {
    static let notGrantRequest = "a grant cannot send that"
    static let grantSessionState = "the session is not in a state a grant may act on"

    public func performGranted(_ request: ClientMessage) async -> [ServerMessage] {
        switch request {
        case .startSession(_, _, let mode?, .claude?, _, _, _, nil, let origin?, _)
            where origin.proposalId != nil && origin.messageId == nil && origin.ideaId == nil && origin.batch == nil
            && origin.revision == nil && SessionBrief.allowedModes.contains(mode):
            return await handle(request, client: nil)
        case .sendText(let sessionId, _, nil, nil, nil):
            if let refusal = grantedSessionRefusal(sessionId, working: false) { return refusal }
            return await handle(request, client: nil)
        case .interrupt(let sessionId):
            if let refusal = grantedSessionRefusal(sessionId, working: true) { return refusal }
            return await handle(request, client: nil)
        case .runCommand(let sessionId, .compact, nil, nil):
            if let refusal = grantedSessionRefusal(sessionId, working: false) { return refusal }
            return await handle(request, client: nil)
        default:
            return [.error(Self.notGrantRequest)]
        }
    }

    /// Nil when a grant may message or control the session now: `working` for an interrupt,
    /// idle otherwise. A store that cannot be read refuses.
    func grantedSessionRefusal(_ sessionId: String, working: Bool) -> [ServerMessage]? {
        guard let session = (try? session(sessionId)) ?? nil, session.drive == .structured, registry.session(sessionId) != nil,
              drive.paused[sessionId] == nil, session.trustPrompt == nil, session.status == (working ? .working : .idle),
              let pending = try? store.pendingDecisions(), !pending.contains(where: { $0.sessionId == sessionId })
        else { return [.error(Self.grantSessionState)] }
        return nil
    }
}
