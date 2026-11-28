import Foundation
import MCProtocol

/// What a sign-in command's screen asks the user to do.
struct LoginRequest: Sendable, Equatable {
    let url: String
    /// Codex's device code; Claude's page shows a code the user pastes back instead.
    let userCode: String?
}

/// Reads the screens of `claude auth login` and `codex login --device-auth` (research
/// lifecycle.md §1.2, §2.2). Only an `https` link on the agent's own sign-in hosts is ever
/// passed on; anything else on the screen is ignored.
enum LoginScreen {
    static let claudeHosts: Set<String> = ["claude.ai", "claude.com", "platform.claude.com", "console.anthropic.com"]
    static let codexHosts: Set<String> = ["auth.openai.com"]
    static let maxURLBytes = 4_096
    /// How long a Codex device code is valid.
    static let deviceCodeLifetime: TimeInterval = 15 * 60

    /// The sign-in command for `agent`'s executable.
    static func command(agent: AgentKind, executable: String) -> [String] {
        agent == .codex ? [executable, "login", "--device-auth"] : [executable, "auth", "login", "--claudeai"]
    }

    static func request(agent: AgentKind, screen: String) -> LoginRequest? {
        let hosts = agent == .codex ? codexHosts : claudeHosts
        guard let url = links(in: screen).first(where: { isAllowed($0, hosts: hosts) }) else { return nil }
        guard agent == .codex else { return LoginRequest(url: url, userCode: nil) }
        guard let code = screen.firstMatch(of: /\b([A-Z0-9]{4}-[A-Z0-9]{4,5})\b/) else { return nil }
        return LoginRequest(url: url, userCode: String(code.1))
    }

    /// Every `https://` link, up to the first whitespace or quote.
    static func links(in screen: String) -> [String] {
        screen.matches(of: /https:\/\/[^\s"'<>`]+/).map { String($0.output) }
    }

    /// `https`, no user, password or port, a listed host, at most `maxURLBytes`.
    static func isAllowed(_ link: String, hosts: Set<String>) -> Bool {
        guard link.utf8.count <= maxURLBytes, let parts = URLComponents(string: link),
              parts.scheme == "https", parts.user == nil, parts.password == nil, parts.port == nil,
              let host = parts.host, hosts.contains(host)
        else { return false }
        return true
    }

    /// The code from Claude's sign-in page (`<code>#<state>`): 8 to 512 bytes of
    /// `[A-Za-z0-9_.~#-]`. Nothing else is ever typed into the sign-in window.
    static func isValidCode(_ code: String) -> Bool {
        (8...512).contains(code.utf8.count) && code.wholeMatch(of: /[A-Za-z0-9_.~#-]+/) != nil
    }

    enum Outcome: Equatable {
        case waiting
        case succeeded
        case failed(String)
    }

    /// Success or a known failure on the screen.
    static func outcome(agent: AgentKind, screen: String) -> Outcome {
        if agent == .claude, screen.contains("Login successful") { return .succeeded }
        if agent == .codex, screen.contains("Successfully logged in") { return .succeeded }
        if screen.contains("device code login is not enabled") {
            return .failed("Device code sign-in is turned off in your ChatGPT security settings.")
        }
        if screen.contains("timed out") { return .failed("The sign-in timed out.") }
        if screen.contains("OAuth error") || screen.contains("Login failed") { return .failed("The sign-in failed.") }
        return .waiting
    }
}
