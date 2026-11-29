import Foundation

/// The environment an agent's process gets: the app's own, without anything that would make
/// the CLI bill an API key, point it at another home, or tell it that it runs inside another
/// agent or inside Octopod.
public enum AgentEnvironment {
    /// A name starting with one of these is dropped. Names are case-sensitive, as the CLIs read them.
    public static let strippedPrefixes = ["CLAUDE", "ANTHROPIC", "MC_"]
    public static let strippedNames: Set<String> = ["OPENAI_API_KEY", "CODEX_API_KEY", "CODEX_HOME"]
    /// Kept although a prefix matches. `CLAUDE_CONFIG_DIR` is where the user keeps Claude's
    /// files: a session reads the same ones as `claude` in the user's terminal.
    public static let keptNames: Set<String> = ["CLAUDE_CONFIG_DIR"]

    /// `base` without the stripped names, except the kept ones. `path`, when there is one, replaces `PATH`: the app
    /// was started by launchd, and the agents and their tools are on the login shell's path.
    public static func scrubbed(_ base: [String: String], path: String?) -> [String: String] {
        let kept = base.filter { name, _ in
            keptNames.contains(name) || !strippedNames.contains(name) && !strippedPrefixes.contains { name.hasPrefix($0) }
        }
        guard let path else { return kept }
        return kept.merging(["PATH": path]) { _, new in new }
    }
}
