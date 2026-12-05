import Foundation

/// The MCP servers the owner turned off in Octopod for one agent (`HostFeature.mcpUseInOctopod`,
/// `ServerMessage.mcpServersOff`). Octopod keeps the set in its own host config, never in the
/// agent's files, and turns each listed server off in every session of the agent through the
/// session's own switch (Claude's `mcp_toggle`). Octopod writes none of the agent's files;
/// whether Claude Code itself remembers the switch per project is not confirmed.
public struct McpServersOff: Codable, Sendable, Hashable {
    /// At most this many names per agent.
    public static let maxNames = 128
    /// A name is at most this many characters, as a session lists it.
    public static let maxNameLength = 128
    /// Where the owner removes a claude.ai connector for good.
    public static let connectorSettings = URL(string: "https://claude.ai/settings/connectors")!

    public let agent: AgentKind
    /// Sorted, each once.
    public let names: [String]

    public init(agent: AgentKind, names: [String]) {
        self.agent = agent
        self.names = Array(Set(names)).sorted()
    }

    /// Whether Octopod can turn a server of `agent` off for its sessions alone: Claude only.
    /// Codex's app-server has no per-thread switch; it turns a server off only by writing its
    /// configuration, which Octopod does not do.
    public static func supports(_ agent: AgentKind) -> Bool {
        agent == .claude
    }

    /// A name Octopod keeps: 1 to `maxNameLength` characters (at most four bytes each), with no
    /// control or format character, so it is sent back exactly as a session listed it.
    public static func isName(_ name: String) -> Bool {
        guard (1...(maxNameLength * 4)).contains(name.utf8.count), name.count <= maxNameLength else { return false }
        return !name.unicodeScalars.contains { [.control, .format, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory) }
    }

    /// A claude.ai connector (`claude.ai Gmail`): set up in claude.ai, so only claude.ai removes it.
    public static func isConnector(_ name: String) -> Bool {
        name.hasPrefix("claude.ai ")
    }
}

extension PresenceStatement {
    /// The statement for turning `names` of `agent` off in Octopod (`off`) or back on: the
    /// SHA-256 of the names, sorted and each once, after a NUL each. A proof for one set, one
    /// agent or one direction never fits another.
    public static func mcpUse(agent: AgentKind, names: [String], off: Bool) -> PresenceStatement {
        .mcpUse(agent: agent, off: off, namesHash: hash(Array(Set(names)).sorted().joined(separator: "\u{0}")))
    }
}
