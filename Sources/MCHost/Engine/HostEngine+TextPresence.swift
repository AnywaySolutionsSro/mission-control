import Foundation
import MCCore
import MCProtocol

/// Text from a laptop that needs a presence proof bound to it (SEC2, security review I2 and
/// I4): an `@` mention the CLI may resolve by reading a file without asking for Read, when it
/// is outside the session's checkout or names a secret, and a slash command that writes the
/// agent's configuration. The rule is `TextPresence`, shared with the client; the host also
/// follows symbolic links, so a link inside the checkout that leads out counts as out.
extension HostEngine {
    /// Why such text is refused, before the presence gate's own words.
    static let textPresenceReason = TextPresence.refusalReason

    /// Nil when `text` may go to `session` from `client`; otherwise the refusal to answer with.
    /// The Studio's own window needs no proof, and is not checked at all.
    func textPresenceRefusal(
        _ text: String, proof: PresenceProof?, session: SessionInfo, client: ClientOutbox?
    ) -> ServerMessage? {
        let connection = client?.presence ?? .local
        guard connection != .local, sessionTextNeedsPresence(text, session: session) else { return nil }
        let statement = PresenceStatement.message(sessionId: session.id, text: text)
        guard let refusal = presence.check(proof, for: statement, from: connection, now: clock()) else { return nil }
        log("host: refused text that needs presence from a remote client: \(refusal)")
        return Self.textRefusal(refusal)
    }

    /// The answer to text a proof was missing for, or did not fit: without one it is
    /// `presenceRequired`, so the client asks for Touch ID and sends again whichever rule fired
    /// here (a link that leads out included); any other refusal is final.
    static func textRefusal(_ refusal: PresenceGate.Refusal) -> ServerMessage {
        let message = textPresenceReason + " " + refusal.message
        return refusal == .missing ? .failure(HostError(.presenceRequired, message: message)) : .error(message)
    }

    /// Whether `text` sent to `session` needs a proof: its mentions resolve against the
    /// session's checkout, and may name that checkout, the project and the session's uploads.
    func sessionTextNeedsPresence(_ text: String, session: SessionInfo) -> Bool {
        let base = checkoutRoot(of: session).path
        let roots = [base, session.projectPath, uploadFolder(of: session.id).path]
        let names = TextPresence.configNames(compose.catalogs[session.id]?.commands ?? [])
        return Self.textNeedsPresence(text, agent: session.agent, base: base, roots: roots, configNames: names)
    }

    /// `TextPresence.needsPresence`, and then each mention again with its symbolic links
    /// followed (and the roots' own), so a link that leads out of the roots counts as out.
    static func textNeedsPresence(
        _ text: String, agent: AgentKind, base: String, roots: [String], configNames: Set<String> = []
    ) -> Bool {
        if TextPresence.needsPresence(text, agent: agent, base: base, roots: roots, configNames: configNames) { return true }
        let resolvedRoots = roots.map(resolved)
        return TextPresence.mentions(in: text).contains { mention in
            let absolute = mention.hasPrefix("/") ? mention : base + "/" + mention
            return !TextPresence.isFree(resolved(absolute), base: "/", roots: resolvedRoots)
        }
    }

    /// `path` as the agent would read it: `.` and `..` applied first (as Node's `path.resolve`
    /// does), then the links of its longest part that exists followed; the rest kept as written.
    static func resolved(_ path: String) -> String {
        var head = URL(fileURLWithPath: "/" + (TextPresence.lexical(path) ?? []).joined(separator: "/"))
        var tail: [String] = []
        while !FileManager.default.fileExists(atPath: head.path) {
            tail.insert(head.lastPathComponent, at: 0)
            head = head.deletingLastPathComponent()
        }
        return ([head.resolvingSymlinksInPath().path] + tail).joined(separator: "/")
    }
}
