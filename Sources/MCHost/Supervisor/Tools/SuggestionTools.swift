import Foundation
import MCProtocol

/// `list_suggestions` (spec §17.5): what the quiet feed holds, so a chat can answer "what
/// needs my attention?". One line per item, urgency, kind and title, never the command an
/// item's card would run. A project's conversation lists only that project's items (S5).
enum SuggestionTools {
    static let listSuggestions = "list_suggestions"
    /// The most the list returns, in UTF-8 bytes.
    static let maxBytes = 6 << 10
    /// The longest title a line shows, in UTF-8 bytes.
    static let maxTitleBytes = 200

    static let group = SupervisorToolGroup(
        name: "suggestions", tools: all,
        guidance: "When the user asks what needs their attention, call \(listSuggestions): it lists the quiet suggestions "
            + "feed (updates, disk, clean-up, ideas). Each item has a card the user acts on; you act on none of them.")

    static let all: [SupervisorTool] = [
        SupervisorTool(
            name: listSuggestions,
            description: "The suggestions feed: outdated packages, macOS updates, disk pressure, clean-up to review and "
                + "new ideas, urgent first (urgency · kind · title). scope: all (the default in the supervisor panel) or "
                + "project (the default, and the only scope, in a project's conversation).",
            inputSchema: SupervisorTool.schema([
                "scope": .object(["type": .string("string"), "enum": .array([.string("all"), .string("project")])]),
            ]),
            kinds: [.chat], needsProject: false, handler: .read(list(_:_:))),
    ]

    /// The feed of the run's scope as lines, within `maxBytes`, then how many were left out.
    @Sendable static func list(_ input: JSONValue, _ context: ToolContext) async -> Result<String, ToolRefusal> {
        let scope = input["scope"]?.stringValue ?? (context.isProjectThread ? "project" : "all")
        let projectPath: String?
        switch (scope, context.isProjectThread) {
        case ("all", false): projectPath = nil
        case ("project", true): projectPath = context.projectPath
        case ("project", false): return .failure(ToolRefusal("refused: this conversation is not about one project"))
        case ("all", true): return .failure(ToolRefusal("refused: a project's conversation lists only its own suggestions"))
        default: return .failure(ToolRefusal("refused: scope is all or project"))
        }
        let feed = await context.reads.suggestions(projectPath)
        // The read is the project's already; an item of another project is still never shown.
        let items = projectPath.map { path in feed.items.filter { $0.projectPath == path } } ?? feed.items
        return .success(text(items, more: feed.more))
    }

    /// One line per item while they fit in `maxBytes`, then "… and N more".
    static func text(_ items: [Suggestion], more: Int) -> String {
        var lines: [String] = []
        var bytes = 0
        // Room for the last line.
        let budget = maxBytes - 64
        for item in items {
            let line = "\(item.urgency.rawValue) · \(item.kind.rawValue) · "
                + SupervisorText.line(TextSanitizer.plain(item.title, maxLength: maxTitleBytes), maxBytes: maxTitleBytes)
            guard bytes + line.utf8.count + 1 <= budget else { break }
            lines.append(line)
            bytes += line.utf8.count + 1
        }
        let left = items.count - lines.count + min(max(more, 0), maxCounted)
        if lines.isEmpty { lines.append("(no suggestions)") }
        if left > 0 { lines.append("… and \(left) more") }
        return lines.joined(separator: "\n")
    }

    /// A count of items left out larger than this is shown as this.
    static let maxCounted = 1_000_000
}
