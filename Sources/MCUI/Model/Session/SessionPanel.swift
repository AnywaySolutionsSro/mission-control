import Foundation
import MCProtocol

/// A read-only panel of the open session (its More menu): what the agent reports about its
/// MCP servers, context, usage, permission rules, hooks, memory files and status. Each one
/// runs one native command (`ClientMessage.runCommand`) and shows its `commandOutput`.
public enum SessionPanel: String, Sendable, CaseIterable {
    case mcp, context, usage, rules, hooks, memory, info

    /// The command whose output the panel shows.
    public var runCommand: SessionCommand {
        switch self {
        case .mcp: .mcpList
        case .context: .context
        case .usage: .usage
        case .rules: .permissionRules
        case .hooks: .hooks
        case .memory: .memoryFiles
        case .info: .status
        }
    }

    /// The panel an output of `command` belongs to; nil for a command no panel shows.
    public init?(command: SessionCommand.Name) {
        guard let panel = Self.allCases.first(where: { $0.runCommand.name == command }) else { return nil }
        self = panel
    }

    public var title: String {
        switch self {
        case .mcp: "MCP servers"
        case .context: "Context"
        case .usage: "Usage and limits"
        case .rules: "Permission rules"
        case .hooks: "Hooks"
        case .memory: "Memory files"
        case .info: "Session info"
        }
    }

    /// The More menu's line under the title.
    public var detail: String {
        switch self {
        case .mcp: "Which servers are connected, and signing in"
        case .context: "How much of the context window is used"
        case .usage: "This session's usage and the plan's limits"
        case .rules: "What the agent may do without asking (read-only)"
        case .hooks: "The hooks that run in this session (read-only)"
        case .memory: "The memory files the agent reads (read-only)"
        case .info: "Version, model, folder and account"
        }
    }

    public var symbol: String {
        switch self {
        case .mcp: "server.rack"
        case .context: "gauge.with.dots.needle.33percent"
        case .usage: "chart.bar"
        case .rules: "checklist"
        case .hooks: "link"
        case .memory: "brain"
        case .info: "info.circle"
        }
    }
}

/// What a panel shows: the agent's output, sanitized and bounded when it arrives, so drawing
/// it never sees raw agent text.
public enum PanelContent: Equatable, Sendable {
    case text(String)
    case table(title: String, rows: [[String]])
    case servers([PanelServer])
    /// The command ran and had nothing to show.
    case done
    /// An output this version cannot draw.
    case unsupported

    public enum Limits {
        public static let textBytes = 64 << 10
        public static let rows = 512
        public static let columns = 16
        public static let cell = 512
        public static let title = 160
    }

    /// `output` made safe to draw; nil for an output that is no panel's (a URL, a fork).
    static func of(_ output: CommandOutput) -> PanelContent? {
        switch output {
        case .done: .done
        case .text(let text): .text(TextSanitizer.multiline(text, maxBytes: Limits.textBytes))
        case .table(let title, let rows):
            .table(
                title: CardText.plain(title, maxLength: Limits.title),
                rows: rows.prefix(Limits.rows).map { $0.prefix(Limits.columns).map { CardText.plain($0, maxLength: Limits.cell) } })
        case .mcp(let servers): .servers(PanelServer.rows(servers))
        case .unknown: .unsupported
        case .rewindPreview, .openURL, .forked: nil
        }
    }
}

/// One MCP server as a panel draws it: its name sanitized for display, and the name exactly
/// as the agent reported it, which is what "Sign in" sends back.
public struct PanelServer: Equatable, Sendable, Identifiable {
    public let name: String
    public let rawName: String
    public let state: McpServerInfo.State
    public let toolCount: Int?

    public var id: String { rawName }

    /// Names longer than this are not servers Octopod sends back (`SessionCatalogStore.Text.name`).
    static let maxNameBytes = 128

    /// The servers, bounded (`SessionCatalogStore.Limits.mcp`), once each, without a name
    /// too long or empty to send back.
    static func rows(_ servers: [McpServerInfo]) -> [PanelServer] {
        var seen: Set<String> = []
        return servers
            .filter { !$0.name.isEmpty && $0.name.utf8.count <= maxNameBytes && seen.insert($0.name).inserted }
            .prefix(SessionCatalogStore.Limits.mcp)
            .map { server in
                PanelServer(
                    name: CardText.plain(server.name, maxLength: AppModel.Limits.name), rawName: server.name,
                    state: server.state, toolCount: server.toolCount.map { max(0, $0) })
            }
    }
}

/// A panel's last known content and whether a fresher one was asked for.
public struct PanelState: Equatable, Sendable {
    public var content: PanelContent?
    public var isRefreshing: Bool
    /// The sign-in page the agent opened for an MCP server (Codex), sanitized; shown as text.
    public var signInURL: String?
}

/// The open panel and every panel's last content, per session, as one value.
public struct SessionPanels: Equatable, Sendable {
    public struct Target: Equatable, Sendable {
        public let sessionId: String
        public let panel: SessionPanel
    }

    /// The panel on screen, if any.
    public private(set) var open: Target?
    private var states: [String: [SessionPanel: PanelState]] = [:]

    public init() {}

    public func state(_ panel: SessionPanel, sessionId: String) -> PanelState {
        states[sessionId]?[panel] ?? PanelState(content: nil, isRefreshing: false, signInURL: nil)
    }

    /// Opened on `panel`, showing what it last showed, and marked refreshing when asked again.
    func opening(_ panel: SessionPanel, sessionId: String, refreshing: Bool) -> SessionPanels {
        var next = self
        next.open = Target(sessionId: sessionId, panel: panel)
        next.update(panel, sessionId) { $0.isRefreshing = refreshing }
        return next
    }

    func closing() -> SessionPanels {
        var next = self
        next.open = nil
        return next
    }

    /// With `content` as the panel's latest; it is no longer refreshing.
    func receiving(_ content: PanelContent, for panel: SessionPanel, sessionId: String) -> SessionPanels {
        var next = self
        next.update(panel, sessionId) {
            $0.content = content
            $0.isRefreshing = false
        }
        return next
    }

    func withSignInURL(_ url: String?, sessionId: String) -> SessionPanels {
        var next = self
        next.update(.mcp, sessionId) { $0.signInURL = url }
        return next
    }

    /// Every refresh stopped (the link dropped: no answer is coming).
    func notRefreshing() -> SessionPanels {
        var next = self
        next.states = states.mapValues { $0.mapValues { PanelState(content: $0.content, isRefreshing: false, signInURL: $0.signInURL) } }
        return next
    }

    /// Only the sessions for which `keep` holds; the open panel closes with its session.
    func keeping(_ keep: (String) -> Bool) -> SessionPanels {
        var next = self
        next.states = states.filter { keep($0.key) }
        if let open, !keep(open.sessionId) {
            next.open = nil
        }
        return next
    }

    private mutating func update(_ panel: SessionPanel, _ sessionId: String, _ change: (inout PanelState) -> Void) {
        var state = self.state(panel, sessionId: sessionId)
        change(&state)
        states[sessionId, default: [:]][panel] = state
    }
}
