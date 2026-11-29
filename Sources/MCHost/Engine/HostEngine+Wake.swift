import Foundation
import MCProtocol

/// Waking a cold session from a laptop. A session whose stored mode lets its agent do more
/// without asking than `rules` gets its agent back only with the user's presence: by
/// "Resume" (`resumeSession`) or, when a laptop's input would start it, by `wakeSession`.
/// The proof is the same (`PresenceStatement.resume`), and it is asked once per cold start,
/// never per message: a session whose agent runs, or is starting, needs none.
extension HostEngine {
    /// Nil when `message` may be applied for `client`; otherwise the answer. `sendText` and
    /// `runCommand` from a laptop to a cold session in a wide mode are refused with the coded
    /// `presenceRequired`: the client signs once, sends `wakeSession`, and sends again. A
    /// command that needs presence of its own carries that proof, which covers the wake.
    func wakeRefusal(_ message: ClientMessage, client: ClientOutbox?) -> ServerMessage? {
        guard let connection = client?.presence, connection != .local else { return nil }
        let sessionId: String
        switch message {
        case .sendText(let id, _, _, _, _): sessionId = id
        case .runCommand(let id, _, _, _):
            // A command that needs a proof of its own carries it (`presenceRefusal`): it covers the wake.
            if case .command? = (try? presenceStatement(for: message))?.0 { return nil }
            sessionId = id
        default: return nil
        }
        guard registry.session(sessionId) == nil, drive.starting[sessionId] == nil else { return nil }
        let found: SessionInfo?
        do {
            found = try session(sessionId)
        } catch {
            log("host: refused a laptop's input to a session the store could not read: \(error)")
            return .error(HostErrorText.storeFailure)
        }
        guard let session = found, session.drive == .structured, PermissionMode.rules.isNarrower(than: session.permissionMode) else {
            return nil
        }
        log("host: a laptop's input would wake session \(session.id) in \(session.permissionMode.rawValue): presence asked")
        return .failure(HostError(.presenceRequired, message: PresenceGate.Refusal.missing.message))
    }

    /// `ClientMessage.wakeSession`: starts the session's agent on its conversation (its proof
    /// was checked by `presenceRefusal`). A session whose agent runs answers nothing.
    func wakeSession(_ sessionId: String) async -> [ServerMessage] {
        await withSession(sessionId) { session in
            _ = try await self.ensureRunning(session)
            self.log("host: woke session \(session.id) for a laptop")
        }
    }
}
