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
        var links: [SignInLink] = []
        // A window named like a driven session is the user's terminal: it is never read.
        let stored = (try? session(sessionId)) ?? nil
        if stored?.drive == nil,
           let screen = try? await tmux.capture(name: tmuxName, lines: Self.signInScreenLines, joined: true) {
            // The agent breaks a long URL into lines at the pane's width (V3, Claude Code 2.1.332).
            let width = (try? await tmux.paneWidth(name: tmuxName)) ?? nil
            links = SignInLinks.find(in: screen, sessionId: sessionId, width: width)
        }
        if let timeline, let session = stored {
            let excerpts = await timeline.excerpts(of: session, limit: Self.signInExcerpts)
            links += SignInLinks.find(in: excerpts.joined(separator: "\n"), sessionId: sessionId).filter { !links.contains($0) }
        }
        return Array(links.filter { listening.contains($0.port) }.prefix(SignInLinks.maxPerText))
    }
}
