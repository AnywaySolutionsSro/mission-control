import MCProtocol

/// A built-in slash command of an agent's CLI, typed into the composer as `/name`.
public struct SlashCommand: Equatable, Hashable, Sendable, Identifiable {
    public let name: String
    public let summary: String

    public var id: String { name }
    /// What the composer shows for it: `/name`.
    public var text: String { "/" + name }
    /// What accepting it leaves in the composer: `/name ` (ready for arguments or Return).
    public var insertion: String { text + " " }

    public init(_ name: String, _ summary: String) {
        self.name = name
        self.summary = summary
    }
}

/// The agents' built-in slash commands, and the composer's filter over them. The host sends
/// no list yet, so these are static (most used first); custom commands come later.
public enum SlashCommands {
    public static let claude: [SlashCommand] = [
        SlashCommand("clear", "Clear the conversation and start fresh"),
        SlashCommand("compact", "Summarise the conversation to free context"),
        SlashCommand("model", "Choose the model"),
        SlashCommand("review", "Review a pull request"),
        SlashCommand("context", "Show what fills the context window"),
        SlashCommand("cost", "Show tokens and cost of this session"),
        SlashCommand("usage", "Show plan usage limits"),
        SlashCommand("init", "Write a CLAUDE.md for this project"),
        SlashCommand("memory", "Edit CLAUDE.md memory files"),
        SlashCommand("permissions", "View or change tool permissions"),
        SlashCommand("agents", "Manage subagents"),
        SlashCommand("mcp", "Manage MCP servers"),
        SlashCommand("hooks", "Manage hooks"),
        SlashCommand("todos", "List the current todo items"),
        SlashCommand("rewind", "Rewind the conversation or code"),
        SlashCommand("resume", "Resume an earlier conversation"),
        SlashCommand("export", "Export the conversation"),
        SlashCommand("add-dir", "Add a working directory"),
        SlashCommand("security-review", "Review pending changes for security issues"),
        SlashCommand("pr-comments", "Show pull request comments"),
        SlashCommand("status", "Show version, model and account"),
        SlashCommand("config", "Open settings"),
        SlashCommand("doctor", "Check the installation"),
        SlashCommand("help", "Show help"),
    ]

    public static let codex: [SlashCommand] = [
        SlashCommand("new", "Start a new conversation"),
        SlashCommand("compact", "Summarise the conversation to free context"),
        SlashCommand("model", "Choose the model and reasoning effort"),
        SlashCommand("approvals", "Choose what runs without asking"),
        SlashCommand("review", "Review the working tree changes"),
        SlashCommand("diff", "Show the git diff"),
        SlashCommand("status", "Show session configuration and token usage"),
        SlashCommand("init", "Write an AGENTS.md for this project"),
        SlashCommand("mention", "Mention a file"),
        SlashCommand("undo", "Undo the last turn's changes"),
        SlashCommand("mcp", "List configured MCP tools"),
        SlashCommand("quit", "Exit Codex"),
    ]

    /// How many suggestions the composer lists at most.
    public static let limit = 6

    public static func all(for agent: AgentKind) -> [SlashCommand] {
        switch agent {
        case .claude: claude
        case .codex: codex
        case .unknown: []
        }
    }

    /// The command name being typed: text that is `/` and then no space or line yet.
    public static func query(in text: String) -> String? {
        guard text.first == "/" else { return nil }
        let rest = text.dropFirst()
        guard !rest.contains(where: \.isWhitespace) else { return nil }
        return String(rest)
    }

    /// The commands matching what is typed, best first: an exact name, then names starting
    /// with it, then names containing it, then summaries containing it; ties keep list order.
    public static func suggestions(for text: String, agent: AgentKind, limit: Int = limit) -> [SlashCommand] {
        guard let query = query(in: text)?.lowercased() else { return [] }
        let ranked = all(for: agent).enumerated().compactMap { index, command in
            rank(command, query: query).map { (rank: $0, index: index, command: command) }
        }
        return ranked
            .sorted { ($0.rank, $0.index) < ($1.rank, $1.index) }
            .prefix(limit)
            .map(\.command)
    }

    static func rank(_ command: SlashCommand, query: String) -> Int? {
        if command.name == query { return 0 }
        if command.name.hasPrefix(query) { return 1 }
        if command.name.contains(query) { return 2 }
        if command.summary.lowercased().contains(query) { return 3 }
        return nil
    }
}

/// The composer's suggestion list state: which row is highlighted, and whether Escape
/// closed the list for the current text. Values only; every change returns a new state.
struct SlashSuggestions: Equatable {
    /// The highlighted row, valid while the text is still `anchor`.
    var selection = 0
    var anchor: String?
    /// The text at which Escape closed the list; typing reopens it.
    var dismissed: String?

    func items(for text: String, agent: AgentKind) -> [SlashCommand] {
        dismissed == text ? [] : SlashCommands.suggestions(for: text, agent: agent)
    }

    /// The highlighted row in `items` (non-empty) for `text`; the first after any typing.
    func highlighted(in items: [SlashCommand], text: String) -> Int {
        anchor == text ? min(selection, items.count - 1) : 0
    }

    /// What `command` does to an open list: the new state and, on accept, the new text.
    /// Nil when the list is closed or the key is not for it.
    func handle(
        _ command: EditorCommand, text: String, items: [SlashCommand]
    ) -> (state: SlashSuggestions, text: String?)? {
        guard !items.isEmpty else { return nil }
        let current = highlighted(in: items, text: text)
        switch command {
        case .up:
            return (moved(to: (current + items.count - 1) % items.count, text: text), nil)
        case .down:
            return (moved(to: (current + 1) % items.count, text: text), nil)
        case .submit where items[current].text == text:
            return nil
        case .submit, .next:
            return (SlashSuggestions(), items[current].insertion)
        case .cancel:
            return (SlashSuggestions(dismissed: text), nil)
        case .previous, .newline, .sendNow:
            return nil
        }
    }

    private func moved(to row: Int, text: String) -> SlashSuggestions {
        SlashSuggestions(selection: row, anchor: text, dismissed: dismissed)
    }
}
