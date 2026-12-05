import Foundation
import MCProtocol

/// Which text from a laptop needs a presence proof bound to that exact text (SEC2, review
/// I2 and I4). One rule for the host, which checks it, and the client, which asks for Touch ID
/// first:
///
/// - an `@` mention that may name a file outside the session's checkout (absolute, `~`, or
///   climbing out with `..`), or that names a secret (`SensitiveNames`). The CLI may read a
///   mentioned file without asking for Read, so the rules would never see it. A mention inside
///   the checkout that names no secret stays free.
/// - a Claude slash command that writes the agent's configuration (`claudeConfigCommands`).
///
/// The rule is lexical: no file is read. The host also resolves symbolic links
/// (`HostEngine.textNeedsPresence`), so a link inside the checkout that leads out counts as out.
public enum TextPresence {
    /// Claude's passthrough commands that write the user's or the project's agent
    /// configuration (settings, output styles, agent files, the fast-mode default). Typed,
    /// they are sent (ruling R13); from a laptop, only with a proof for the exact text.
    public static let claudeConfigCommands: Set<String> = [
        "config", "output-style", "autocompact", "advisor", "import", "agents", "fast",
    ]

    /// True when `text`, sent to a session of `agent` whose relative mentions resolve against
    /// `base`, needs a proof. `roots` are the folders a mention may name freely; `configNames`
    /// the names and aliases of the session's catalog rows marked `changesUserConfig`.
    public static func needsPresence(
        _ text: String, agent: AgentKind, base: String, roots: [String], configNames: Set<String> = []
    ) -> Bool {
        configCommand(text, agent: agent, configNames: configNames) != nil || !riskyMentions(text, base: base, roots: roots).isEmpty
    }

    /// The names (and aliases) of the catalog rows that write the agent's configuration.
    public static func configNames(_ commands: [AgentCommandInfo]) -> Set<String> {
        Set(commands.filter(\.changesUserConfig).flatMap { [$0.name] + $0.aliases })
    }

    /// The configuration-writing command `text` runs, by its typed name lower-cased: one of
    /// Claude's `claudeConfigCommands`, or any of `configNames` (compared lower-cased); nil
    /// for any other text.
    public static func configCommand(_ text: String, agent: AgentKind, configNames: Set<String> = []) -> String? {
        let names = Set(configNames.map { $0.lowercased() }).union(agent == .claude ? claudeConfigCommands : [])
        for candidate in [text, folded(text)] {
            let trimmed = candidate.drop(while: { $0.isWhitespace })
            guard trimmed.first == "/" else { continue }
            let name = trimmed.dropFirst().prefix(while: { !$0.isWhitespace }).lowercased()
            if names.contains(name) { return name }
        }
        return nil
    }

    /// The mentions in `text` that are not free: outside every root, or naming a secret.
    /// Look-alikes (U+FF20 for `@`, U+FF0F for `/`) count as what they look like.
    public static func riskyMentions(_ text: String, base: String, roots: [String]) -> [String] {
        let all = mentions(in: text) + mentions(in: folded(text))
        var seen = Set<String>()
        return all.filter { seen.insert($0).inserted && !isFree($0, base: base, roots: roots) }
    }

    /// Each `@` followed by anything but white space: the run up to the next white space, or,
    /// when it opens with a quote, everything up to the closing quote (or the end).
    public static func mentions(in text: String) -> [String] {
        let scalars = Array(text.unicodeScalars)
        var found: [String] = []
        var index = 0
        while index < scalars.count {
            defer { index += 1 }
            guard scalars[index] == "@", index + 1 < scalars.count, !scalars[index + 1].properties.isWhitespace else {
                continue
            }
            var end = index + 1
            if scalars[end] == "\"" || scalars[end] == "'" {
                let quote = scalars[end]
                end += 1
                let start = end
                while end < scalars.count, scalars[end] != quote { end += 1 }
                found.append(String(String.UnicodeScalarView(scalars[start..<end])))
            } else {
                let start = end
                while end < scalars.count, !scalars[end].properties.isWhitespace { end += 1 }
                found.append(String(String.UnicodeScalarView(scalars[start..<end])))
            }
            index = end
        }
        return found
    }

    /// True when `mention` resolves, without following links, inside one of `roots` and names
    /// no secret. `~` (the Studio's home, which the laptop cannot place) is never free.
    public static func isFree(_ mention: String, base: String, roots: [String]) -> Bool {
        guard !mention.hasPrefix("~"), !SensitiveNames.isSensitive(path: mention) else { return false }
        let absolute = mention.hasPrefix("/") ? mention : base + "/" + mention
        guard let path = lexical(absolute) else { return false }
        return roots.compactMap(lexical).contains { path.starts(with: $0) }
    }

    /// The components of absolute `path` with `.` and `..` applied; nil when `..` climbs above `/`.
    public static func lexical(_ path: String) -> [String]? {
        var parts: [String] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            switch part {
            case ".": continue
            case "..":
                guard !parts.isEmpty else { return nil }
                parts.removeLast()
            default: parts.append(String(part))
            }
        }
        return parts
    }

    /// `text` without its control and format scalars (white space kept), compatibility-mapped.
    static func folded(_ text: String) -> String {
        var kept = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            let category = scalar.properties.generalCategory
            if (category == .control || category == .format) && !scalar.properties.isWhitespace { continue }
            kept.append(scalar)
        }
        return String(kept).precomposedStringWithCompatibilityMapping
    }
}
