import Foundation
import MCProtocol

/// One row of the command palette (⌘K) or of the composer's `/` list: what it is called,
/// what it does, and what choosing it does. Every string is sanitized for display.
public struct PaletteRow: Equatable, Identifiable, Sendable {
    /// What choosing the row does. Only `run` reaches the host as a command; `insert` only
    /// fills the composer, and nothing is sent until the user sends it.
    public enum Action: Equatable, Sendable {
        case run(SessionCommand), needsArgument(SessionCommand.Name), insert(String), openPanel(SessionPanel)
        case show(AgentCommandInfo.Surface, argument: String?), openTerminal(reason: String)
    }

    public let id: String
    /// `/name` for a command, `@name` for an agent.
    public let title: String
    public let summary: String
    public let section: String
    public let action: Action
    /// Set when running it writes the user's agent configuration.
    public let caution: String?

    /// The key that does the same, drawn from the shortcut table. No row has one yet.
    public var keyHint: String? { nil }

    /// The text `/` completion puts into the composer: the title and a space.
    var insertion: String { title + " " }
}

/// The palette's rows, a pure function of the session's catalog and the query: typing in
/// the palette or after `/` never asks the host anything (spec §8a.1). Without a catalog
/// (a session the host drives through its terminal) the agents' static lists stand in.
///
/// The catalog is the agent's text. A command or agent whose name is empty, too long, or
/// not plain ASCII (letters, digits, `-`, `_`, `:` and `.`, not first `-` or `.`) is left
/// out, because its name goes back into the composer; repeats keep the first.
public enum CommandPalette {
    public enum Section {
        public static let octopod = "Octopod"
        public static let commands = "Commands"
        public static let skills = "Skills"
        public static let agents = "Agents"
    }

    /// What a terminal row says when the catalog gives no reason.
    static let defaultTerminalReason = "Only the agent's own terminal can do this."

    public static func rows(catalog: SessionCatalog?, agent: AgentKind, query: String, limit: Int = 50) -> [PaletteRow] {
        let all = catalog.map { catalogRows($0, agent: agent) } ?? fallbackRows(agent)
        return ranked(all, query: normalized(query), limit: limit)
    }

    /// What Return does to a typed `/name args`: nil sends the text as typed (an unknown
    /// name, or one the agent runs itself). A command Octopod handles never reaches the
    /// agent as text; one it has nothing for reads `.show(.unknown, …)` and is refused.
    public static func resolve(typed text: String, catalog: SessionCatalog?) -> PaletteRow.Action? {
        guard let catalog, let (name, argument) = parse(text) else { return nil }
        guard let command = catalog.commands.prefix(SessionCatalogStore.Limits.commands).first(where: {
            $0.name == name || $0.aliases.contains(name)
        }), isSafeName(command.name), command.route != .passthrough else { return nil }
        return action(for: command.route, name: command.name, argument: argument) ?? .show(.unknown, argument: nil)
    }

    // MARK: Rows

    static func catalogRows(_ catalog: SessionCatalog, agent: AgentKind) -> [PaletteRow] {
        var seen: Set<String> = []
        let commands = catalog.commands.prefix(SessionCatalogStore.Limits.commands).compactMap { command in
            isSafeName(command.name) && seen.insert(command.name).inserted ? row(for: command, agent: agent) : nil
        }
        var seenAgents: Set<String> = []
        let agents = catalog.agents.prefix(SessionCatalogStore.Limits.agents).compactMap { name in
            isSafeName(name) && seenAgents.insert(name).inserted ? agentRow(name) : nil
        }
        // A stable sort by section keeps each section in the catalog's order.
        let sorted = commands.enumerated().sorted {
            (sectionOrder($0.element.section), $0.offset) < (sectionOrder($1.element.section), $1.offset)
        }
        return sorted.map(\.element) + agents
    }

    static func row(for command: AgentCommandInfo, agent: AgentKind) -> PaletteRow? {
        guard let action = action(for: command.route, name: command.name, argument: nil) else { return nil }
        return PaletteRow(
            id: "command:" + command.name, title: "/" + command.name,
            summary: CardText.plain(command.summary, maxLength: SessionCatalogStore.Text.summary),
            section: section(for: command), action: action,
            caution: command.changesUserConfig ? caution(for: agent) : nil)
    }

    static func agentRow(_ name: String) -> PaletteRow {
        PaletteRow(
            id: "agent:" + name, title: "@" + name, summary: "Mention this agent", section: Section.agents,
            action: .insert("@" + name + " "), caution: nil)
    }

    static func fallbackRows(_ agent: AgentKind) -> [PaletteRow] {
        SlashCommands.all(for: agent).map { command in
            PaletteRow(
                id: "command:" + command.name, title: command.text, summary: command.summary,
                section: Section.commands, action: .insert(command.insertion), caution: nil)
        }
    }

    /// Octopod's own surfaces first, then the agent's commands, its skills, its agents.
    static func section(for command: AgentCommandInfo) -> String {
        switch command.route {
        case .native, .ui: Section.octopod
        case .passthrough, .terminal: command.source == .skill ? Section.skills : Section.commands
        }
    }

    static func sectionOrder(_ section: String) -> Int {
        [Section.octopod, Section.commands, Section.skills, Section.agents].firstIndex(of: section) ?? 4
    }

    static func caution(for agent: AgentKind) -> String {
        switch agent {
        case .claude: "Changes your Claude settings"
        case .codex: "Changes your Codex settings"
        case .unknown: "Changes your agent's settings"
        }
    }

    // MARK: Ranking

    /// Without a leading `/`, spaces or capitals.
    static func normalized(_ query: String) -> String {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.hasPrefix("/") ? String(trimmed.dropFirst()) : trimmed
    }

    /// `SlashCommands.rank` over the rows: exact name, prefix, contains, then summary;
    /// ties keep section and catalog order.
    static func ranked(_ rows: [PaletteRow], query: String, limit: Int) -> [PaletteRow] {
        let count = max(limit, 0)
        guard !query.isEmpty else { return Array(rows.prefix(count)) }
        let matches = rows.enumerated().compactMap { index, row in
            SlashCommands.rank(name: String(row.title.dropFirst()), summary: row.summary, query: query)
                .map { (rank: $0, index: index, row: row) }
        }
        return matches.sorted { ($0.rank, $0.index) < ($1.rank, $1.index) }.prefix(count).map(\.row)
    }

    // MARK: Actions

    static func action(for route: AgentCommandInfo.Route, name: String, argument: String?) -> PaletteRow.Action? {
        switch route {
        case .passthrough:
            return .insert("/" + name + " ")
        case .terminal(let reason):
            let shown = CardText.plain(reason, maxLength: SessionCatalogStore.Text.summary)
            return .openTerminal(reason: shown.isEmpty ? defaultTerminalReason : shown)
        case .ui(let surface):
            return surface == .unknown ? nil : .show(surface, argument: argument)
        case .native(let native):
            return nativeAction(native, argument: argument)
        }
    }

    /// A native command's row: a panel, a command run at once, or the argument sheet. A
    /// typed argument runs only when it passes the sheet's checks (`CommandArgument`).
    /// Nil for commands that act on one message or task (their menus offer them).
    static func nativeAction(_ name: SessionCommand.Name, argument: String?) -> PaletteRow.Action? {
        if let panel = panel(for: name) { return .openPanel(panel) }
        switch name {
        case .compact: return .run(.compact(instructions: argument))
        case .newConversation: return .run(.newConversation)
        case .fork: return .run(.fork(itemId: nil))
        case .reloadPlugins: return .run(.reloadPlugins)
        case .reloadSkills: return .run(.reloadSkills)
        case .export: return .run(.export)
        case .queueList: return .run(.queueList)
        case .cleanBackground: return .run(.cleanBackground)
        case .review, .addDirectory, .goal:
            let review = CommandArgument.ReviewChoice.custom
            return argument.flatMap { CommandArgument.command(name, text: $0, review: review) }.map { .run($0) }
                ?? .needsArgument(name)
        default: return nil
        }
    }

    static func panel(for name: SessionCommand.Name) -> SessionPanel? {
        switch name {
        case .mcpList, .mcpReconnect, .mcpToggle, .mcpLogin: .mcp
        case .context: .context
        case .usage: .usage
        case .status, .memoryMode: .info
        case .permissionRules: .rules
        case .hooks: .hooks
        case .memoryFiles: .memory
        default: nil
        }
    }

    // MARK: Names

    /// `/name rest`: the name up to the first space or line, and the rest trimmed (nil when empty).
    static func parse(_ text: String) -> (name: String, argument: String?)? {
        guard text.first == "/" else { return nil }
        let body = text.dropFirst()
        let name = body.prefix { !$0.isWhitespace }
        guard !name.isEmpty else { return nil }
        let rest = body.dropFirst(name.count).trimmingCharacters(in: .whitespacesAndNewlines)
        return (String(name), rest.isEmpty ? nil : rest)
    }

    static func isSafeName(_ name: String) -> Bool {
        guard let first = name.utf8.first, name.utf8.count <= SessionCatalogStore.Text.name,
              first != UInt8(ascii: "-"), first != UInt8(ascii: ".") else { return false }
        return name.utf8.allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
                 UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"), UInt8(ascii: "_"),
                 UInt8(ascii: ":"), UInt8(ascii: "."): true
            default: false
            }
        }
    }
}
