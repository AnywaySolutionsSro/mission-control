import Foundation
import MCProtocol

/// R1-auth: the sign-in pages a session shows (MCP OAuth, `/login`, Codex) that wait on a
/// localhost callback on this Mac. Found on the session's screen (wrapped lines joined) and
/// in its latest messages, and kept only while the session listens on the callback's port,
/// so a page already answered, or an old one in the scrollback, is never offered again.
extension HostEngine {
    /// Screen lines (with scrollback) read for sign-in links.
    static let signInScreenLines = 200
    /// Latest messages read for sign-in links.
    static let signInExcerpts = 4

    func signInLinks(sessionId: String, tmuxName: String, ports: [SessionPort]) async -> [SignInLink] {
        let listening = Set(ports.map(\.port))
        guard !listening.isEmpty else { return [] }
        var texts: [String] = []
        if let screen = try? await tmux.capture(name: tmuxName, lines: Self.signInScreenLines, joined: true) {
            texts.append(screen)
        }
        if let timeline, let session = try? session(sessionId) {
            texts += await timeline.excerpts(of: session, limit: Self.signInExcerpts)
        }
        return SignInLinks.find(in: texts.joined(separator: "\n"), sessionId: sessionId)
            .filter { listening.contains($0.port) }
    }
}
