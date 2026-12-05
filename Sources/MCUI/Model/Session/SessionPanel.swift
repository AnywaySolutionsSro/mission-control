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
        case .rewindPreview, .openURL, .forked, .signInPage: nil
        }
    }
}

/// One MCP server as a panel draws it. Only a server whose name sanitizing leaves as it is
/// is kept, so the name shown is exactly the name "Sign in" sends back.
public struct PanelServer: Equatable, Sendable, Identifiable {
    public let name: String
    public let state: McpServerInfo.State
    public let toolCount: Int?

    public var id: String { name }

    /// Names longer than this are not servers Octopod sends back (`SessionCatalogStore.Text.name`).
    static let maxNameBytes = 128

    /// The servers, bounded (`SessionCatalogStore.Limits.mcp`), once each, without a name
    /// that is empty, too long to send back, or changed by sanitizing.
    static func rows(_ servers: [McpServerInfo]) -> [PanelServer] {
        var seen: Set<String> = []
        return servers
            .filter { server in
                !server.name.isEmpty && server.name.utf8.count <= maxNameBytes
                    && CardText.plain(server.name, maxLength: AppModel.Limits.name) == server.name
                    && seen.insert(server.name).inserted
            }
            .prefix(SessionCatalogStore.Limits.mcp)
            .map { PanelServer(name: $0.name, state: $0.state, toolCount: $0.toolCount.map { max(0, $0) }) }
    }
}

/// A panel's last known content, when it came, and whether a fresher one is on its way.
public struct PanelState: Equatable, Sendable {
    public var content: PanelContent?
    /// When `content` arrived from the agent; nil for none, or for the catalog's list.
    public var receivedAt: Date?
    /// When the agent was last asked, while its answer is awaited.
    public var requestedAt: Date?
    /// Why the last refresh ended without an answer (sanitized).
    public var failure: String?

    public var isRefreshing: Bool { requestedAt != nil }

    static let empty = PanelState(content: nil, receivedAt: nil, requestedAt: nil, failure: nil)
}

/// The open panel, every panel's last content per session, and each session's MCP sign-in,
/// as one value.
public struct SessionPanels: Equatable, Sendable {
    public struct Target: Equatable, Sendable {
        public let sessionId: String
        public let panel: SessionPanel
    }

    /// The panel on screen, if any.
    public private(set) var open: Target?
    private var states: [String: [SessionPanel: PanelState]] = [:]
    private var signIns: [String: McpSignIn] = [:]

    public init() {}

    public func state(_ panel: SessionPanel, sessionId: String) -> PanelState {
        states[sessionId]?[panel] ?? .empty
    }

    /// The MCP sign-in this client asked for in `sessionId`, if any.
    public func signIn(sessionId: String) -> McpSignIn? {
        signIns[sessionId]
    }

    /// Opened on `panel`, showing what it last showed; asked again at `requestedAt` (nil: offline).
    func opening(_ panel: SessionPanel, sessionId: String, requestedAt: Date?) -> SessionPanels {
        var next = self
        next.open = Target(sessionId: sessionId, panel: panel)
        next.update(panel, sessionId) {
            $0.requestedAt = requestedAt
            $0.failure = nil
        }
        return next
    }

    func closing() -> SessionPanels {
        var next = self
        next.open = nil
        return next
    }

    /// With `content` as the panel's latest, received at `at` (nil: not from the agent).
    func receiving(_ content: PanelContent, for panel: SessionPanel, sessionId: String, at: Date?) -> SessionPanels {
        var next = self
        next.update(panel, sessionId) {
            $0.content = content
            $0.receivedAt = at ?? $0.receivedAt
            $0.requestedAt = nil
            $0.failure = nil
        }
        return next
    }

    func with(signIn: McpSignIn?, sessionId: String) -> SessionPanels {
        var next = self
        next.signIns[sessionId] = signIn
        return next
    }

    /// Every refresh asked before `cutoff` (all, when nil) ends with `failure`.
    func failingRefreshes(before cutoff: Date?, _ failure: String) -> SessionPanels {
        var next = self
        next.states = states.mapValues { panels in
            panels.mapValues { state in
                guard let asked = state.requestedAt, cutoff.map({ asked <= $0 }) ?? true else { return state }
                return PanelState(content: state.content, receivedAt: state.receivedAt, requestedAt: nil, failure: failure)
            }
        }
        return next
    }

    /// Every sign-in page awaited since before `cutoff` (all, when nil) ends with `failure`.
    func failingSignIns(before cutoff: Date?, _ failure: String) -> SessionPanels {
        var next = self
        next.signIns = signIns.mapValues { signIn in
            guard signIn.page == .waiting, cutoff.map({ signIn.sentAt <= $0 }) ?? true else { return signIn }
            return signIn.with(page: .failed(failure))
        }
        return next
    }

    /// The refresh of `sessionId`'s panel that runs `command` (each of its refreshes, when
    /// nil) ends with `failure`, and so does its waiting sign-in page for `mcpLogin` (or nil).
    func failing(sessionId: String, command: SessionCommand.Name?, _ failure: String) -> SessionPanels {
        var next = self
        for (panel, state) in states[sessionId] ?? [:]
        where state.requestedAt != nil && (command == nil || panel.runCommand.name == command) {
            next.states[sessionId]?[panel] = PanelState(
                content: state.content, receivedAt: state.receivedAt, requestedAt: nil, failure: failure)
        }
        if command == nil || command == .mcpLogin, let signIn = signIns[sessionId], signIn.page == .waiting {
            next.signIns[sessionId] = signIn.with(page: .failed(failure))
        }
        return next
    }

    /// Only the sessions for which `keep` holds; the open panel closes with its session.
    func keeping(_ keep: (String) -> Bool) -> SessionPanels {
        var next = self
        next.states = states.filter { keep($0.key) }
        next.signIns = signIns.filter { keep($0.key) }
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
