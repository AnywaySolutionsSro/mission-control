import Foundation
import MCProtocol

/// The one thing that has the keyboard (spec §8a.4, rule 1): a session's composer, its
/// conversation list, an approval card, the sidebar (every list outside a session), the
/// terminal pane, or a transient thing open over them.
public enum FocusTarget: Hashable, Sendable {
    case composer(sessionId: String)
    case conversation(sessionId: String)
    case approval(UUID)
    case sidebar
    case terminal(sessionId: String)
    case transient(Transient)

    /// What opens over the rest and gives focus back when it closes.
    public enum Transient: Hashable, Sendable {
        /// The `@` picker over the composer.
        case completion
        /// The command palette (⌘K).
        case palette
        /// A sheet or a question bar, by name (`FocusSheet`).
        case sheet(String)
        case panel(SessionPanel)
        /// Rewind, opened by Esc Esc.
        case rewind
        /// The shortcut overlay (`?`, ⌘/).
        case shortcuts
        /// The Agents view (⌘⇧A): the session's subagents and background tasks.
        case agents
    }

    /// The session the target belongs to, when it names one.
    public var sessionId: String? {
        switch self {
        case .composer(let id), .conversation(let id), .terminal(let id): id
        case .approval, .sidebar, .transient: nil
        }
    }

    public var isApprovalCard: Bool {
        if case .approval = self { return true }
        return false
    }

    public var isTransient: Bool {
        if case .transient = self { return true }
        return false
    }
}

/// The names of the sheets `FocusTarget.Transient.sheet` carries.
public enum FocusSheet {
    public static let commandArgument = "command-argument"
    public static let newSession = "new-session"
    public static let signIn = "sign-in"
    public static let review = "review"
    /// A text field that is not the composer: search, a session's name, a reply, a form field.
    public static let field = "field"
    /// "Allow everything?" in the composer, once Tab moved the keyboard to it.
    public static let bypass = "bypass"
}
