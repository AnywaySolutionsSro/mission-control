import Foundation
import MCProtocol

/// R1-auth: the sign-in pages a session shows (MCP OAuth, `/login`, Codex) that wait on a
/// localhost callback on this Mac. Found in what the session's agent wrote lately (its
/// streamed text and command output, `RecentOutput`), newest first, and kept only while
/// the session listens on the callback's port, so a page already answered, or an old one
/// further up, is never offered again. No pane is read.
extension HostEngine {
    /// Remembers the text of a streamed delta or an item for `signInLinks`.
    func noteOutput(_ event: AgentEvent, of sessionId: String) {
        let text: String
        switch event {
        case .textDelta(_, let delta):
            text = delta
        case .item(let item):
            switch item.kind {
            case .assistantText(let reply): text = "\n" + reply + "\n"
            case .toolCall(let call): text = "\n" + call.summary + "\n" + (call.detail ?? "") + "\n"
            default: return
            }
        default:
            return
        }
        // Changed in place: a copy per delta would copy the kept text each time.
        drive.recentOutput[sessionId, default: RecentOutput()].append(text)
    }

    /// The sign-in links in the session's recent output whose callback port it listens on,
    /// newest first, at most `SignInLinks.maxPerText`.
    func signInLinks(sessionId: String, ports: [SessionPort]) -> [SignInLink] {
        let listening = Set(ports.map(\.port))
        guard !listening.isEmpty, let recent = drive.recentOutput[sessionId] else { return [] }
        // Lines newest first: the cap on links read then keeps the newest ones.
        let newestFirst = recent.text().split(separator: "\n", omittingEmptySubsequences: true).reversed().joined(separator: "\n")
        return SignInLinks.find(in: newestFirst, sessionId: sessionId).filter { listening.contains($0.port) }
    }
}
