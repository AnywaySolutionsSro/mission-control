import Foundation
import MCProtocol

/// The agent New session preselects, and each agent's model and effort for new sessions:
/// Settings → Agents. Kept on this Mac, so a laptop and the Studio can differ; unset means
/// "the host's default".
extension SessionDefaults {
    static let defaultAgentKey = "MissionControl.sessionDefaultAgent"

    static func modelKey(_ agent: AgentKind) -> String {
        "MissionControl.sessionModel." + agent.rawValue
    }

    static func effortKey(_ agent: AgentKind) -> String {
        "MissionControl.sessionEffort." + agent.rawValue
    }

    /// Claude or Codex; nil when unset (or an unknown value).
    public var defaultAgent: AgentKind? {
        defaults.string(forKey: Self.defaultAgentKey).flatMap(AgentKind.init(rawValue:)).flatMap { $0 == .unknown ? nil : $0 }
    }

    public func save(defaultAgent: AgentKind?) {
        defaults.set(defaultAgent?.rawValue, forKey: Self.defaultAgentKey)
    }

    public func model(for agent: AgentKind) -> String? {
        defaults.string(forKey: Self.modelKey(agent))
    }

    public func effort(for agent: AgentKind) -> String? {
        defaults.string(forKey: Self.effortKey(agent))
    }

    public func save(model: String?, effort: String?, for agent: AgentKind) {
        defaults.set(model, forKey: Self.modelKey(agent))
        defaults.set(effort, forKey: Self.effortKey(agent))
    }
}
