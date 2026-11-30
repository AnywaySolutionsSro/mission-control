import Foundation

/// Whether an agent trusts a project folder, as the host read it from the agent itself
/// (`ServerMessage.folderTrust`, `HostFeature.folderTrust`). Only Codex keeps such a record:
/// it runs **Allow everything** only in a folder it trusts.
public struct FolderTrust: Codable, Sendable, Hashable {
    public enum State: String, Codable, Sendable {
        case trusted, untrusted
        /// The host could not tell (`failure` says why), or a state from a newer host. Never
        /// read as trusted.
        case unknown

        public init(from decoder: any Decoder) throws {
            self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
        }
    }

    public let agent: AgentKind
    public let projectPath: String
    /// The folder as the Studio's user would write it: `~/…` under the Studio's home
    /// (`shown(_:home:)`). Shown only when it names the same folder (`displayPath`).
    public let shownPath: String
    public let state: State
    /// Why the trust could not be read or recorded, in the host's fixed words; nil otherwise.
    public let failure: String?

    public init(agent: AgentKind, projectPath: String, shownPath: String, state: State, failure: String? = nil) {
        self.agent = agent
        self.projectPath = projectPath
        self.shownPath = shownPath
        self.state = state
        self.failure = failure
    }

    public var isTrusted: Bool { state == .trusted }

    /// What trusting a folder lets Codex do, shown with the confirmation, word for word.
    public static let disclosure = "Codex will load this folder's own settings, including any MCP servers it defines, "
        + "now and in every later session. Every later Codex session in this folder may then run without asking. "
        + "Trust only folders you trust."

    /// What the confirmation shows before **Trust this folder in Codex** runs, word for word.
    public var confirmation: String {
        "Codex will record that it trusts \(displayPath)."
    }

    /// `shownPath` when it is the full path, or `~/` and a tail that the full path ends with,
    /// where what `~` stands for is a macOS home folder (`/Users/<name>` or `/var/root`), both
    /// without hidden characters and the tail without `..`; otherwise the full path, cleaned.
    public var displayPath: String {
        let full = TextSanitizer.plain(projectPath, maxLength: Self.maxPathBytes)
        guard full == projectPath, shownPath == TextSanitizer.plain(shownPath, maxLength: Self.maxPathBytes) else { return full }
        guard shownPath.hasPrefix("~/"), !shownPath.split(separator: "/").contains("..") else { return full }
        let tail = shownPath.dropFirst(1)
        guard tail.count > 1, projectPath.hasSuffix(tail) else { return full }
        return Self.isHome(String(projectPath.dropLast(tail.count))) ? shownPath : full
    }

    /// A macOS home folder: `/Users/<name>` or root's `/var/root`.
    static func isHome(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        return path == "/var/root" || (parts.count == 3 && parts[0].isEmpty && parts[1] == "Users" && !parts[2].isEmpty)
    }

    /// `path` with the Studio's `home` written as `~`, else `path` itself.
    public static func shown(_ path: String, home: String) -> String {
        let root = home.hasSuffix("/") ? String(home.dropLast()) : home
        guard !root.isEmpty else { return path }
        if path == root { return "~" }
        return path.hasPrefix(root + "/") ? "~" + path.dropFirst(root.count) : path
    }

    public static let maxPathBytes = 4_096
}

/// Why a start (`startSession`) or a resume (`resumeConversation`) failed, as
/// `HostError.reason` carries it to a client that reads it (`HostFeature.startOutcomes`).
/// A newer host's reason reads as `unknown`.
public enum StartFailureReason: String, Codable, Sendable, CaseIterable {
    /// Codex does not trust the folder, so it refuses **Allow everything** there.
    case untrustedFolder
    /// The agent is not signed in on the Studio.
    case signInRequired
    /// The agent is signed in with an API key, which Octopod never bills.
    case apiKeyInUse
    /// This version of the agent is not one Octopod drives.
    case unsupportedVersion
    /// The session's own worktree could not be made.
    case worktree
    /// The agent did not start, or did not complete its handshake.
    case agentFailed
    case unknown

    public init(from decoder: any Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
    }
}
