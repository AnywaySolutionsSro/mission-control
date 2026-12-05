import Foundation
import MCProtocol

/// R1-auth: the sign-in pages a session shows (MCP OAuth, `/login`, Codex) that wait on a
/// localhost callback on this Mac. Found in what the session's agent wrote lately
/// (`RecentOutput`: streamed text, its replies and its tool calls' one-line summaries, never
/// a tool's output, which a web page or a file could fill), newest first, and kept only while
/// the session listens on the callback's port, so a page already answered, or an old one
/// further up, is never offered again. No pane is read.
extension HostEngine {
    /// Remembers the text of a streamed delta, a reply or a tool call's summary for `signInLinks`.
    func noteOutput(_ event: AgentEvent, of sessionId: String) {
        let text: String
        switch event {
        case .textDelta(_, let delta):
            text = delta
        case .item(let item):
            switch item.kind {
            case .assistantText(let reply): text = "\n" + reply + "\n"
            case .toolCall(let call): text = "\n" + call.summary + "\n"
            default: return
            }
        default:
            return
        }
        // Changed in place: a copy per delta would copy the kept text each time.
        drive.recentOutput[sessionId, default: RecentOutput()].append(text)
    }

    /// The sign-in links in the session's recent output whose callback port it listens on,
    /// newest first, at most `SignInLinks.maxPerText`. Links on other ports never count
    /// towards that cap.
    func signInLinks(sessionId: String, ports: [SessionPort]) -> [SignInLink] {
        let listening = Set(ports.map(\.port))
        guard !listening.isEmpty, let recent = drive.recentOutput[sessionId] else { return [] }
        var found: [SignInLink] = []
        for line in recent.text().split(separator: "\n").reversed() where found.count < SignInLinks.maxPerText {
            for link in SignInLinks.find(in: String(line), sessionId: sessionId)
            where listening.contains(link.port) && !found.contains(link) {
                found.append(link)
            }
        }
        return Array(found.prefix(SignInLinks.maxPerText))
    }
}
