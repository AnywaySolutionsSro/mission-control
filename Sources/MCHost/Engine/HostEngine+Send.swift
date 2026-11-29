import Foundation
import MCProtocol

/// The user's messages to a session: `sendText`, and "send now" (`sendNow`).
extension HostEngine {
    /// Types `raw` into the session. `now` presses Claude Code's "send now" instead of
    /// `Enter`; any other agent gets an ordinary send, and nothing at all for an empty
    /// draft (a bare `Enter` could answer a dialog).
    func send(_ raw: String, to sessionId: String, now: Bool) async -> [ServerMessage] {
        let text = Self.normalizeLineBreaks(raw)
        guard text.utf8.count <= Self.maxTextBytes else { return [.error("text too long")] }
        guard !Self.hasControlCharacters(text) else { return [.error("invalid characters")] }
        if let refusal = paneRefusal(sessionId) ?? terminalOnlyRefusal(sessionId) { return refusal }
        return await withSession(sessionId) { session in
            if now, session.agent == .claude {
                try await self.tmux.sendNow(name: session.name, text: text)
            } else if now, text.isEmpty {
                return
            } else {
                try await self.tmux.sendText(name: session.name, text: text)
            }
            self.noteActivity(of: session.id)
            // The agent has new input, so it is working again (a failure here is only logged).
            _ = self.setStatus(of: session.id, to: .working)
        }
    }
}
