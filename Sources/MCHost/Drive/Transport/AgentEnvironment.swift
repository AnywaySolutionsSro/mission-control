import Foundation

/// The environment an agent's process gets: the app's own, without anything that would make
/// the CLI bill an API key, send its requests to another address, point it at another home,
/// or tell it that it runs inside another agent or inside Octopod.
public enum AgentEnvironment {
    /// A name starting with one of these is dropped: the agents' own variables, their
    /// providers' (keys, base URLs, organisations), the agent the host was started from
    /// (`AI_AGENT`) and the app's own (`MC_`). Names are case-sensitive, as the CLIs read them.
    public static let strippedPrefixes = ["CLAUDE", "ANTHROPIC", "CODEX", "OPENAI", "AZURE_OPENAI", "AI_AGENT", "MC_"]
    /// A name ending with one of these is a provider's key or address, whichever provider
    /// (`GEMINI_API_KEY`, `OLLAMA_BASE_URL`, `LITELLM_API_BASE`): dropped too, so a
    /// custom Codex provider cannot be reached through the app's environment.
    public static let strippedSuffixes = ["_API_KEY", "_API_BASE", "_API_URL", "_API_HOST", "_BASE_URL"]
    /// Kept although a prefix matches. `CLAUDE_CONFIG_DIR` is where the user keeps Claude's
    /// files: a session reads the same ones as `claude` in the user's terminal.
    public static let keptNames: Set<String> = ["CLAUDE_CONFIG_DIR"]

    /// Whether `name` is dropped from an agent's environment.
    public static func strips(_ name: String) -> Bool {
        guard !keptNames.contains(name) else { return false }
        return strippedPrefixes.contains { name.hasPrefix($0) } || strippedSuffixes.contains { name.hasSuffix($0) }
    }

    /// `base` without the stripped names, except the kept ones. `path`, when there is one, replaces `PATH`: the app
    /// was started by launchd, and the agents and their tools are on the login shell's path.
    public static func scrubbed(_ base: [String: String], path: String?) -> [String: String] {
        let kept = base.filter { name, _ in !strips(name) }
        guard let path else { return kept }
        return kept.merging(["PATH": path]) { _, new in new }
    }
}
