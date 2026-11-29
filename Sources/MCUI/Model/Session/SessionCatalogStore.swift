import Foundation
import MCProtocol

/// The latest `SessionCatalog` of each session, as an immutable value: what the composer's
/// mode cycle, its model menu and (later) the palette and completion offer.
///
/// A catalog is the agent's text, relayed by the host: every list is cut to `Limits` here,
/// so a hostile or broken one cannot grow the client; strings are sanitized where drawn.
public struct SessionCatalogStore: Equatable, Sendable {
    public enum Limits {
        /// The palette filters this many per keystroke within budget (spec §8a.1: 500).
        public static let commands = 1_000
        public static let agents = 256
        public static let models = 64
        public static let mcp = 128
    }

    private var bySession: [String: SessionCatalog] = [:]

    public init() {}

    public func catalog(for sessionId: String) -> SessionCatalog? {
        bySession[sessionId]
    }

    /// With `catalog` as its session's latest, its lists bounded.
    public func applying(_ catalog: SessionCatalog) -> SessionCatalogStore {
        var next = self
        next.bySession[catalog.sessionId] = Self.bounded(catalog)
        return next
    }

    /// Only the sessions for which `keep` holds.
    public func keeping(_ keep: (String) -> Bool) -> SessionCatalogStore {
        var next = SessionCatalogStore()
        next.bySession = bySession.filter { keep($0.key) }
        return next
    }

    static func bounded(_ catalog: SessionCatalog) -> SessionCatalog {
        var seen: Set<PermissionMode> = []
        return SessionCatalog(
            sessionId: catalog.sessionId,
            commands: Array(catalog.commands.compactMap(bounded).prefix(Limits.commands)),
            agents: Array(catalog.agents.filter { $0.utf8.count <= Text.name }.prefix(Limits.agents)),
            models: Array(catalog.models.compactMap(bounded).prefix(Limits.models)),
            // Once each, in the catalog's order: the order ⇧⇥ cycles them.
            modes: catalog.modes.filter { seen.insert($0).inserted },
            mcp: Array(catalog.mcp.filter { $0.name.utf8.count <= Text.name }.prefix(Limits.mcp)),
            apps: Array(catalog.apps.filter { $0.utf8.count <= Text.name }.prefix(Limits.agents)))
    }

    /// A command with its texts cut to `Text`; nil when its name is too long to be one
    /// (a name is sent back as typed, so it is never cut).
    static func bounded(_ command: AgentCommandInfo) -> AgentCommandInfo? {
        guard command.name.utf8.count <= Text.name else { return nil }
        return AgentCommandInfo(
            name: command.name, summary: cut(command.summary, Text.summary),
            argumentHint: command.argumentHint.map { cut($0, Text.hint) },
            aliases: Array(command.aliases.filter { $0.utf8.count <= Text.name }.prefix(Text.aliases)),
            source: command.source, route: bounded(command.route), changesUserConfig: command.changesUserConfig)
    }

    static func bounded(_ route: AgentCommandInfo.Route) -> AgentCommandInfo.Route {
        guard case .terminal(let reason) = route else { return route }
        return .terminal(reason: cut(reason, Text.summary))
    }

    /// A model with its label cut and only the efforts that fit; nil when its id is too
    /// long (an id is sent back to the host, so it is never cut).
    static func bounded(_ model: AgentModelOption) -> AgentModelOption? {
        guard model.id.utf8.count <= Text.modelId else { return nil }
        let efforts = Array(model.efforts.filter { $0.utf8.count <= Text.effort }.prefix(Text.efforts))
        return AgentModelOption(
            id: model.id, label: cut(model.label, Text.name), efforts: efforts,
            defaultEffort: model.defaultEffort.flatMap { efforts.contains($0) ? $0 : nil })
    }

    /// At most `limit` characters, read without scanning the rest of a huge string.
    static func cut(_ text: String, _ limit: Int) -> String {
        TimelineText.bounded(text, limit)
    }

    /// Limits on the catalog's strings: names and ids in UTF-8 bytes (checked without
    /// a scan), texts in scalars; and counts per entry.
    public enum Text {
        public static let name = 64
        public static let summary = 240
        public static let hint = 120
        public static let modelId = 128
        public static let effort = 32
        public static let efforts = 12
        public static let aliases = 8
    }
}
