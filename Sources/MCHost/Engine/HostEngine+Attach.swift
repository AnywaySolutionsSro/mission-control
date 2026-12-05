import Foundation
import MCProtocol

/// Which Studio terminal windows `mc-relay` may attach a laptop to (SEC1 I1).
///
/// The relay asks with `authorizeAttach` before it runs `tmux attach`. Presence is checked
/// first, like every sensitive request (`presenceStatement`: `PresenceStatement.attach`). Then
/// only a window Octopod opened itself for a person to type in is allowed: a session's
/// hand-off window while the session is in a terminal, or an agent's sign-in window while it
/// is open. Anything the host cannot tell is refused.
extension HostEngine {
    /// Whether `window` is a terminal window Octopod opened and still holds open.
    func isAttachable(_ window: String) async -> Bool {
        guard Self.isBoundedSessionId(window) else { return false }
        // Only Claude signs in in a terminal (`TerminalHandoff.openSignIn`): its window alone.
        if window == TerminalHandoff.signInWindow(.claude) {
            return await handoff.signInIsOpen(.claude) == true
        }
        guard let sessions = try? store.sessions(),
              let session = sessions.first(where: { $0.name == window }), session.drive == .terminal
        else { return false }
        do throws(HandoffFailure) {
            return try await handoff.hasWindow(session)
        } catch {
            return false
        }
    }
}
