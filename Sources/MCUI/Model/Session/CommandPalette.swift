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
        /// Rewind files or the conversation to the session's last message, or fork from its
        /// newest item (the rewind surface asks before anything changes).
        case rewind(RewindKind)
        /// ⌘K only: shows another session, or a project's page (spec §8a.3).
        case openSession(String), openProject(String)
        /// ⌘K only: one of the Supervisor's rows, or the typed text sent to the Supervisor as
        /// a question. The text is a message, never run as a command.
        case supervisor(SupervisorPaletteRows.Row), askSupervisor(String)
        /// ⌘K only: the next step of the goals on screen, opened as the board's Return opens it.
        case startStep(UUID)
        /// ⌘K only: locks the app now, as ⌃⌘L does (`AppModel.lockApp`).
        case lockApp
    }

    public enum RewindKind: Equatable, Sendable {
        case files, conversation, fork
    }

    public let id: String
    /// `/name` for a command, `@name` for an agent.
    public let title: String
    public let summary: String
    public let section: String
    public let action: Action
    /// Set when running it writes the user's agent configuration.
    public let caution: String?

    /// The key that does the same, drawn from the shortcut table: the Agents row's, and ⌥↩ on
    /// the row that asks the Supervisor.
    public var keyHint: String? {
        if id == CommandPalette.agentsRow.id { return ShortcutCatalog.hint(for: .openAgents) }
        if case .askSupervisor = action { return ShortcutCatalog.hint(for: .askSupervisor) }
        if action == .lockApp { return ShortcutCatalog.hint(for: .lockApp) }
        return nil
    }

    /// The text `/` completion puts into the composer: the title and a space.
    var insertion: String { title + " " }
}

/// What a typed `/review x` can be matched against: the session's branch and upstream, and
/// its recent commits (`AppModel.knownRefs`).
public struct KnownRefs: Equatable, Sendable {
    public var branches: Set<String> = []
    public var commits: [String] = []

    public static let none = KnownRefs()

    public init(branches: Set<String> = [], commits: [String] = []) {
        self.branches = branches
        self.commits = commits
    }
}

/// The palette's rows, the Agents row first: built once per catalog (`index`), then ranked
/// per keystroke. Typing in the palette or after `/` never asks the host anything (spec
/// §8a.1). Without a catalog
/// (a session the host drives through its terminal) the agents' static lists stand in.
///
/// The catalog is the agent's text:
/// - a command or agent whose name is empty, too long, or not plain ASCII (letters, digits,
///   `-`, `_`, `:` and `.`, not first `-` or `.`) is left out, because its name goes back
///   into the composer;
/// - names are compared without case. Where two collide, a native or UI route beats text,
///   then an Octopod or built-in source beats a custom one or a skill, then catalog order;
///   a kept command's aliases also take their names, so nothing can pose as `/context`.
public enum CommandPalette {
    public enum Section {
        public static let octopod = "Octopod"
        public static let commands = "Commands"
        public static let skills = "Skills"
        public static let agents = "Agents"
        public static let sessions = "Sessions"
        public static let projects = "Projects"
    }

    /// The mark before a session's or a project's name in the palette (dropped for ranking).
    static let placeMark = "›"
    /// The most sessions and projects ⌘K lists.
    static let maxPlaces = 200

    /// ⌘K's rows for going elsewhere: the other sessions, newest activity first, then the
    /// projects. Names are cleaned and cut; nothing here reaches the host.
    public static func placeRows(sessions: [SessionRowModel], projects: [ProjectInfo], except sessionId: String) -> [PaletteRow] {
        let others = sessions.filter { $0.id != sessionId }.sorted { $0.lastActivity > $1.lastActivity }.prefix(maxPlaces)
        let sessionRows = others.map { session in
            PaletteRow(
                id: "session:" + session.id, title: placeMark + CardText.plain(session.name, maxLength: 80),
                summary: CardText.plain(session.projectName + " · " + session.task, maxLength: 160), section: Section.sessions,
                action: .openSession(session.id), caution: nil)
        }
        let projectRows = projects.prefix(maxPlaces).map { project in
            PaletteRow(
                id: "project:" + project.path, title: placeMark + CardText.plain(project.name, maxLength: 80),
                summary: "Open the project's page", section: Section.projects, action: .openProject(project.path), caution: nil)
        }
        return sessionRows + projectRows
    }

    /// What a terminal row says when the catalog gives no reason.
    static let defaultTerminalReason = "Only the agent's own terminal can do this."

    /// Counts sanitized strings while set, for the budget test.
    @TaskLocal static var probe: SanitizeProbe?

    public static func rows(catalog: SessionCatalog?, agent: AgentKind, query: String, limit: Int = 50) -> [PaletteRow] {
        index(catalog: catalog, agent: agent).ranked(query: query, limit: limit).rows
    }

    /// The session's rows, sanitized, in section order: the work done once per catalog.
    public static func index(catalog: SessionCatalog?, agent: AgentKind) -> PaletteIndex {
        guard let catalog else { return fallbackIndex(agent) }
        return PaletteIndex(rows: catalogRows(catalog, agent: agent))
    }

    /// What Return does to a typed `/name args`: nil sends the text as typed (an unknown
    /// name, or one the agent runs itself). An exact name wins over an alias. A command
    /// Octopod handles never reaches the agent as text; one it has nothing for reads
    /// `.show(.unknown, …)` and is refused.
    public static func resolve(typed text: String, catalog: SessionCatalog?, refs: KnownRefs = .none) -> PaletteRow.Action? {
        guard let catalog, let (name, argument) = parse(text) else { return nil }
        let commands = effective(catalog.commands)
        let folded = name.lowercased()
        guard let command = commands.first(where: { $0.name.lowercased() == folded })
            ?? commands.first(where: { $0.aliases.contains { $0.lowercased() == folded } }),
            command.route != .passthrough else { return nil }
        return action(for: command.route, name: command.name, argument: argument, refs: refs)
            ?? .show(.unknown, argument: nil)
    }

    // MARK: Rows

    static func catalogRows(_ catalog: SessionCatalog, agent: AgentKind) -> [PaletteRow] {
        let commands = effective(catalog.commands).compactMap { row(for: $0, agent: agent) }
        var seenAgents: Set<String> = []
        let agents = catalog.agents.prefix(SessionCatalogStore.Limits.agents).compactMap { name in
            isSafeName(name) && seenAgents.insert(name.lowercased()).inserted ? agentRow(name) : nil
        }
        // A stable sort by section keeps each section in the catalog's order.
        let sorted = commands.enumerated().sorted {
            (sectionOrder($0.element.section), $0.offset) < (sectionOrder($1.element.section), $1.offset)
        }
        return [agentsRow] + sorted.map(\.element) + agents
    }

    /// Octopod's own first row: the Agents view (⌘⇧A), in every session.
    static let agentsRow = PaletteRow(
        id: "octopod:agents", title: "Agents", summary: "Subagents and background tasks, with Stop",
        section: Section.octopod, action: .show(.background, argument: nil), caution: nil)

    /// The commands that are listed and typed: safe names, one per name (case folded), the
    /// strongest of a collision kept, in catalog order. At most `Limits.commands` are read.
    static func effective(_ all: [AgentCommandInfo]) -> [AgentCommandInfo] {
        let commands = Array(all.prefix(SessionCatalogStore.Limits.commands))
        let strongestFirst = commands.indices.filter { isSafeName(commands[$0].name) }
            .sorted { (strength(commands[$0]), $0) < (strength(commands[$1]), $1) }
        var taken: Set<String> = []
        var kept: [Int] = []
        for index in strongestFirst where !taken.contains(commands[index].name.lowercased()) {
            kept.append(index)
            taken.insert(commands[index].name.lowercased())
            taken.formUnion(commands[index].aliases.map { $0.lowercased() })
        }
        return kept.sorted().map { commands[$0] }
    }

    /// Lower is stronger: Octopod's own handling first, then the agent's built-ins.
    static func strength(_ command: AgentCommandInfo) -> Int {
        let route = switch command.route {
        case .native, .ui: 0
        case .passthrough, .terminal: 2
        }
        let source = command.source == .octopod || command.source == .builtin ? 0 : 1
        return route + source
    }

    static func row(for command: AgentCommandInfo, agent: AgentKind) -> PaletteRow? {
        guard let action = action(for: command.route, name: command.name, argument: nil, refs: .none) else { return nil }
        return PaletteRow(
            id: "command:" + command.name, title: "/" + command.name,
            summary: plain(command.summary, SessionCatalogStore.Text.summary),
            section: section(for: command), action: action,
            caution: command.changesUserConfig ? caution(for: agent) : nil)
    }

    static func agentRow(_ name: String) -> PaletteRow {
        PaletteRow(
            id: "agent:" + name, title: "@" + name, summary: "Mention this agent", section: Section.agents,
            action: .insert("@" + name + " "), caution: nil)
    }

    static let claudeFallback = PaletteIndex(rows: fallbackRows(.claude))
    static let codexFallback = PaletteIndex(rows: fallbackRows(.codex))
    static let noFallback = PaletteIndex(rows: [])

    /// The static list's rows, built once.
    static func fallbackIndex(_ agent: AgentKind) -> PaletteIndex {
        switch agent {
        case .claude: claudeFallback
        case .codex: codexFallback
        case .unknown: noFallback
        }
    }

    static func fallbackRows(_ agent: AgentKind) -> [PaletteRow] {
        [agentsRow] + SlashCommands.all(for: agent).map { command in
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

    /// Without a leading `/`, spaces or capitals.
    static func normalized(_ query: String) -> String {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.hasPrefix("/") ? String(trimmed.dropFirst()) : trimmed
    }

    /// The one way catalog text is sanitized here (counted by `probe`).
    static func plain(_ text: String, _ limit: Int) -> String {
        probe?.record()
        return CardText.plain(text, maxLength: limit)
    }

    // MARK: Actions

    static func action(
        for route: AgentCommandInfo.Route, name: String, argument: String?, refs: KnownRefs
    ) -> PaletteRow.Action? {
        switch route {
        case .passthrough:
            return .insert("/" + name + " ")
        case .terminal(let reason):
            let shown = plain(reason, SessionCatalogStore.Text.summary)
            return .openTerminal(reason: shown.isEmpty ? defaultTerminalReason : shown)
        case .ui(let surface):
            return surface == .unknown ? nil : .show(surface, argument: argument)
        case .native(let native):
            return nativeAction(native, argument: argument, refs: refs)
        }
    }

    /// A native command's row: a panel, a command run at once, or the argument sheet. A
    /// typed argument runs only when it passes the sheet's checks (`CommandArgument`);
    /// otherwise the sheet opens with it. Rewinds and fork go to the rewind surface. Nil for
    /// commands that act on one task or queued message (their menus offer them).
    static func nativeAction(_ name: SessionCommand.Name, argument: String?, refs: KnownRefs = .none) -> PaletteRow.Action? {
        if let panel = panel(for: name) { return .openPanel(panel) }
        switch name {
        case .newConversation: return .run(.newConversation)
        case .rewindFiles: return .rewind(.files)
        case .rewindConversation: return .rewind(.conversation)
        case .fork: return .rewind(.fork)
        case .reloadPlugins: return .run(.reloadPlugins)
        case .reloadSkills: return .run(.reloadSkills)
        case .export: return .run(.export)
        case .queueList: return .run(.queueList)
        case .cleanBackground: return .run(.cleanBackground)
        case .compact where argument == nil: return .run(.compact(instructions: nil))
        case .compact, .review, .addDirectory, .goal:
            let review = CommandArgument.reviewChoice(for: argument, refs: refs)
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
