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
            commands: Array(catalog.commands.prefix(Limits.commands)),
            agents: Array(catalog.agents.prefix(Limits.agents)),
            models: Array(catalog.models.prefix(Limits.models)),
            // Once each, in the catalog's order: the order ⇧⇥ cycles them.
            modes: catalog.modes.filter { seen.insert($0).inserted },
            mcp: Array(catalog.mcp.prefix(Limits.mcp)))
    }
}
