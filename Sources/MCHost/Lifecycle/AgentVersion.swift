import Foundation

/// A CLI's `major.minor.patch`, compared numerically.
struct AgentVersion: Sendable, Comparable, CustomStringConvertible {
    let major: Int
    let minor: Int
    let patch: Int

    /// Text longer than this is never searched.
    static let maxTextBytes = 4_096

    var description: String { "\(major).\(minor).\(patch)" }

    /// The first `N.N.N` in `text` (`2.1.332 (Claude Code)`, `codex-cli 0.172.0`,
    /// `0.172.0-aarch64-apple-darwin`); each part at most 6 digits.
    static func parse(_ text: String) -> AgentVersion? {
        guard text.utf8.count <= maxTextBytes,
              let match = text.firstMatch(of: /(?:^|[^0-9.])(\d{1,6})\.(\d{1,6})\.(\d{1,6})(?!\.?[0-9])/),
              let major = Int(match.1), let minor = Int(match.2), let patch = Int(match.3)
        else { return nil }
        return AgentVersion(major: major, minor: minor, patch: patch)
    }

    static func < (lhs: AgentVersion, rhs: AgentVersion) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }
}
