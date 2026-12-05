import Foundation
import MCProtocol
import Observation

/// The MCP servers turned off in Octopod (`HostFeature.mcpUseInOctopod`), as the host last
/// sent them, with what this client changed and the host has not confirmed yet.
///
/// - `host` is the host's set per agent (`ServerMessage.mcpServersOff`).
/// - `held` are servers the banner's **Don't ask for these** turned off behind its Undo toast:
///   they count as off here while the toast is up, and are sent only when it goes.
/// - `asked` are the sheet's switches sent and not answered yet: the switch shows the new
///   position until the host's next set for that agent, or its refusal.
@MainActor
@Observable
public final class McpOffModel {
    public private(set) var host: [AgentKind: Set<String>] = [:]
    public private(set) var held: [AgentKind: Set<String>] = [:]
    public private(set) var asked: [AgentKind: [String: Bool]] = [:]
    /// The banner's **Don't ask for these** is waiting for Touch ID: another click is ignored.
    var asking = false

    public init() {}

    /// Whether `name` of `agent` counts as off in Octopod here.
    public func isOff(_ name: String, agent: AgentKind) -> Bool {
        if held[agent]?.contains(name) == true { return true }
        return asked[agent]?[name] ?? host[agent]?.contains(name) ?? false
    }

    /// The names of `agent` that count as off.
    public func offNames(_ agent: AgentKind) -> Set<String> {
        let asked = asked[agent] ?? [:]
        let kept = (host[agent] ?? []).filter { asked[$0] != false }
        return kept.union(asked.filter(\.value).keys).union(held[agent] ?? [])
    }

    func apply(_ off: McpServersOff) {
        host[off.agent] = Set(off.names.prefix(McpServersOff.maxNames))
        asked[off.agent] = nil
    }

    /// A new snapshot: the host sends its sets again after it, when there are any, so none is
    /// left from before. What the banner holds stays until its toast goes.
    func snapshotArrived() {
        host = [:]
        asked = [:]
    }

    /// A switch was sent.
    func ask(_ name: String, agent: AgentKind, off: Bool) {
        asked[agent, default: [:]][name] = off
    }

    /// The host refused a change, or it could not be sent: the switches show its set again.
    func refused() {
        asked = [:]
    }

    func hold(_ names: Set<String>, agent: AgentKind) {
        held[agent, default: []].formUnion(names)
    }

    func release(_ names: Set<String>, agent: AgentKind) {
        held[agent]?.subtract(names)
    }
}
