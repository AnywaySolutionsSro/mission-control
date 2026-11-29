import Foundation
import MCProtocol

/// Host-side proof of presence (W4-SEC2, R1 cross-cutting): which client messages are
/// sensitive, and the check `handle` makes before applying one.
extension HostEngine {
    /// The statement `message` must be proven for, or nil when it needs no proof: approving
    /// a pending request the rules escalated (not one merely "not covered"), starting or
    /// resuming a session that accepts edits or runs everything without asking, switching a
    /// session to run everything without asking, trusting a folder, and adding or removing a
    /// project source.
    func presenceStatement(for message: ClientMessage) -> (PresenceStatement, PresenceProof?)? {
        switch message {
        case .decide(let id, .allow, _, let proof, let scope, let form, let switchMode):
            // An allow "for this session" adds a rule the agent then applies by itself: it
            // needs a proof even for a request the rules merely do not cover.
            guard let record = (try? store.pendingDecisions())?.first(where: { $0.id == id }),
                  record.question == nil, record.ruleReason != Self.undecidedReason || scope == .session
            else { return nil }
            // The proof is for this approval as asked: its scope, its mode and its values.
            return (.approve(record, scope: scope, form: form, switchMode: switchMode), proof)
        case .setSessionMode(let sessionId, .bypass, let proof):
            return (.setMode(sessionId: sessionId, mode: .bypass), proof)
        case .startSession(let path, _, let mode, _, _, _, _, let proof, _, _):
            return Self.startStatement(path, mode, proof)
        case .resumeConversation(let path, _, _, let mode, _, _, let proof):
            return Self.startStatement(path, mode, proof)
        case .answerTrustPrompt(let sessionId, true, let proof):
            return (.trust(sessionId: sessionId), proof)
        case .addProjectSource(let path, let kind, let depth, _, let proof):
            return (.addSource(path: path, kind: kind, depth: depth ?? ProjectSourceLimits.depths.lowerBound), proof)
        case .removeProjectSource(let path, let proof):
            return (.removeSource(path: path), proof)
        default:
            return nil
        }
    }

    private static func startStatement(
        _ path: String, _ mode: PermissionMode?, _ proof: PresenceProof?
    ) -> (PresenceStatement, PresenceProof?)? {
        guard let mode, mode != .rules else { return nil }
        return (.start(projectPath: path, mode: mode), proof)
    }

    /// Nil when `message` may be applied for `client`; otherwise the error to answer with.
    func presenceRefusal(_ message: ClientMessage, client: ClientOutbox?) -> ServerMessage? {
        guard let (statement, proof) = presenceStatement(for: message) else { return nil }
        let connection = client?.presence ?? .local
        guard let refusal = presence.check(proof, for: statement, from: connection, now: clock()) else { return nil }
        log("host: refused a request that needs presence from a remote client: \(refusal)")
        return .error(refusal.message)
    }
}
