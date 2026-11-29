import Foundation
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

/// The agents' built-in slash commands, and the ranking the palette and the composer's `/`
/// list share. The session's catalog (`CommandPalette`) is the real list; these static ones
/// (most used first) are only the fallback for a session without one.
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

    /// 0 for an exact name, 1 for a name starting with `query`, 2 for a name containing it,
    /// 3 for a summary containing it (ignoring case); nil otherwise. `query` is lowercase.
    static func rank(name: String, summary: String, query: String) -> Int? {
        rank(folded: name.lowercased(), summary: summary.lowercased(), query: query)
    }

    /// `rank` over a name and summary already lowercased (`PaletteIndex` folds them once).
    static func rank(folded name: String, summary: String, query: String) -> Int? {
        if name == query { return 0 }
        if name.hasPrefix(query) { return 1 }
        if name.contains(query) { return 2 }
        if summary.contains(query) { return 3 }
        return nil
    }
}

/// The composer's `/` list state: which row is highlighted, and whether Escape closed the
/// list for the current text. Values only; every change returns a new state. Accepting a
/// row only fills the composer with `/name `: nothing runs until the user sends it.
struct SlashSuggestions: Equatable {
    /// The highlighted row, valid while the text is still `anchor`.
    var selection = 0
    var anchor: String?
    /// The text at which Escape closed the list; typing reopens it.
    var dismissed: String?

    /// The commands matching the `/word` being typed, best first, ranked over the session's
    /// prebuilt rows (`PaletteIndex`), at most `SlashCommands.limit` of them after leaving
    /// out agents; `hidden` counts the rest.
    func listing(for text: String, index: PaletteIndex) -> RankedRows {
        guard dismissed != text, let query = SlashCommands.query(in: text) else { return .none }
        return index.ranked(query: query, limit: SlashCommands.limit) { $0.title.hasPrefix("/") }
    }

    func items(for text: String, index: PaletteIndex) -> [PaletteRow] {
        listing(for: text, index: index).rows
    }

    /// The highlighted row in `items` (non-empty) for `text`; the first after any typing.
    func highlighted(in items: [PaletteRow], text: String) -> Int {
        anchor == text ? min(selection, items.count - 1) : 0
    }

    /// Tab, → at the end, or Return on a partial name: the highlighted row's `/name ` and
    /// a closed list. Nil when the list is closed.
    func acceptHighlighted(in items: [PaletteRow], text: String) -> (state: SlashSuggestions, text: String)? {
        guard !items.isEmpty else { return nil }
        return (SlashSuggestions(), items[highlighted(in: items, text: text)].insertion)
    }

    /// What `command` does to an open list: the new state and, on accept, the new text.
    /// Nil when the list is closed or the key is not for it.
    func handle(
        _ command: EditorCommand, text: String, items: [PaletteRow]
    ) -> (state: SlashSuggestions, text: String?)? {
        guard !items.isEmpty else { return nil }
        let current = highlighted(in: items, text: text)
        switch command {
        case .up:
            return (moved(to: (current + items.count - 1) % items.count, text: text), nil)
        case .down:
            return (moved(to: (current + 1) % items.count, text: text), nil)
        case .submit where items[current].title == text:
            return nil
        case .submit, .next:
            return acceptHighlighted(in: items, text: text).map { ($0.state, $0.text) }
        case .cancel:
            return (SlashSuggestions(dismissed: text), nil)
        case .previous, .newline, .right:
            return nil
        }
    }

    private func moved(to row: Int, text: String) -> SlashSuggestions {
        SlashSuggestions(selection: row, anchor: text, dismissed: dismissed)
    }
}

/// The composer's last `/` listing, kept while neither the text, the list state nor the
/// session's rows change: the body and the key handler of one update rank once.
@MainActor
final class SuggestionMemo {
    private var key: (text: String, state: SlashSuggestions, version: UUID)?
    private var value = RankedRows.none

    func listing(_ suggestions: SlashSuggestions, text: String, index: PaletteIndex) -> RankedRows {
        if let key, key.text == text, key.state == suggestions, key.version == index.version {
            return value
        }
        value = suggestions.listing(for: text, index: index)
        key = (text, suggestions, index.version)
        return value
    }
}
