import Foundation
import MCProtocol

/// Which window asked for the sign-in: the sheet opens there.
public enum LoginOrigin: Equatable, Sendable {
    case session, settings
}

/// A sign-in of the host's agent, driven from this Mac. Holds no token: only the link
/// Codex gave the host, the terminal Claude's sign-in runs in, and the outcome.
public struct LoginFlow: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        /// Codex: `beginLogin` sent; the host is asking Codex for its sign-in page.
        case starting
        /// Codex: the sign-in page to open.
        case prompt(LoginPrompt)
        /// Claude: it signs in in a terminal on the Studio.
        case terminal(TerminalStep)
        case succeeded
        case failed(String)
    }

    /// Claude's sign-in terminal: not opened yet, being opened, or open as the tmux window
    /// `window` on the Studio.
    public enum TerminalStep: Equatable, Sendable {
        case ready, opening
        case open(window: String)
    }

    public let agent: AgentKind
    public let origin: LoginOrigin
    public let phase: Phase
    /// Codex: opening its page in this Mac's browser.
    public let opening: LoginOpening

    init(agent: AgentKind, origin: LoginOrigin, phase: Phase, opening: LoginOpening = .idle) {
        self.agent = agent
        self.origin = origin
        self.phase = phase
        self.opening = opening
    }

    func with(phase: Phase) -> LoginFlow {
        LoginFlow(agent: agent, origin: origin, phase: phase, opening: opening)
    }

    func with(opening: LoginOpening) -> LoginFlow {
        LoginFlow(agent: agent, origin: origin, phase: phase, opening: opening)
    }

    /// The window the host runs `agent`'s sign-in in. Any other name is never attached to.
    public static func windowName(_ agent: AgentKind) -> String { "login-" + agent.rawValue }

    /// The Codex sign-in page, once the host sent it.
    public var prompt: LoginPrompt? {
        if case .prompt(let prompt) = phase { return prompt }
        return nil
    }

    public var isFinished: Bool {
        switch phase {
        case .succeeded, .failed: true
        case .starting, .prompt, .terminal: false
        }
    }

    /// Waiting on the host's answer to a request (a refusal ends it).
    var awaitsHost: Bool {
        phase == .starting || phase == .terminal(.opening)
    }
}

/// Opening Codex's sign-in page on this Mac: on a client its callback port is forwarded to
/// the Studio first (`SignInModel.openLogin`).
public enum LoginOpening: Equatable, Sendable {
    case idle, opening
    /// Open in the browser; `forwardedPort` while this Mac forwards the callback.
    case opened(forwardedPort: Int?)
    case failed(String)
}

/// What Codex's sign-in asks: open `link` and sign in there, before `expiresAt`.
public struct LoginPrompt: Equatable, Sendable {
    public let link: LoginLink
    public let expiresAt: Date?

    /// "Link expires in 9:05", "Link expired — start again", or nil without an expiry.
    public func countdown(now: Date) -> String? {
        guard let expiresAt else { return nil }
        let seconds = Int(expiresAt.timeIntervalSince(now).rounded(.down))
        guard seconds > 0 else { return "Link expired — start again" }
        return String(format: "Link expires in %d:%02d", seconds / 60, seconds % 60)
    }
}

/// The sign-in link, checked before it is shown or opened: only an `https` address with a
/// host and no user, password or port. Anything else is never opened.
public enum LoginLink: Equatable, Sendable {
    case valid(URL)
    case invalid

    static let maxBytes = 4_096
    static let forbidden = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)

    public init(_ raw: String) {
        guard raw.utf8.count <= Self.maxBytes,
              !raw.unicodeScalars.contains(where: Self.forbidden.contains),
              let parts = URLComponents(string: raw), parts.scheme?.lowercased() == "https",
              parts.user == nil, parts.password == nil, parts.port == nil,
              let host = parts.host, !host.isEmpty, let url = parts.url
        else {
            self = .invalid
            return
        }
        self = .valid(url)
    }

    public var url: URL? {
        if case .valid(let url) = self { return url }
        return nil
    }

    /// The address as shown: the link itself, or why there is none.
    public var display: String {
        url?.absoluteString ?? "The host sent a link that isn’t a secure https address, so it isn’t shown."
    }
}
