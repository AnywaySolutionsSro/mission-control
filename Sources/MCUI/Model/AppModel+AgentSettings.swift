import Foundation
import MCProtocol

/// One agent as Settings → Agents shows it.
public struct AgentSettingsRow: Equatable, Sendable, Identifiable {
    public let agent: AgentKind
    /// "Installed · v2.1.4", "Not installed", "Installed, not answering".
    public let installation: String
    /// "Signed in", "Signed in · ends in 3d", "Signed out", "Unknown".
    public let signIn: String
    public let isSignedOut: Bool
    /// "v2.2.0 available", nil when up to date or unknown.
    public let update: String?
    public let canUpdate: Bool
    public let isUsable: Bool
    public let models: [AgentModelOption]

    public var id: AgentKind { agent }
}

/// Settings → Agents: the defaults New session uses, and the agents' state and actions.
extension AppModel {
    /// The agents the host reported (Claude first).
    public func agentSettingsRows() -> [AgentSettingsRow] {
        agents.inventory.filter { $0.agent != .unknown }.map(settingsRow)
    }

    /// The longest "why it can't be used" a row shows.
    static let maxUnusableReason = 120

    private func settingsRow(_ status: AgentStatus) -> AgentSettingsRow {
        let version = status.version.map { "v" + CardText.plain($0, maxLength: AgentStore.Limits.version) }
        // Why the host can't use it (a Codex Octopod does not support), when it says.
        let unusable = status.unusableReason.map { CardText.plain($0, maxLength: Self.maxUnusableReason) } ?? "Installed, not answering"
        let installation = !status.installed
            ? "Not installed"
            : (status.usable ? ["Installed", version].compactMap { $0 }.joined(separator: " · ") : unusable)
        let latest = status.latestVersion.map { CardText.plain($0, maxLength: AgentStore.Limits.version) }
        let update = status.updateAvailable == true ? (latest.map { "v" + $0 + " available" } ?? "Update available") : nil
        return AgentSettingsRow(
            agent: status.agent, installation: installation, signIn: signInText(status),
            isSignedOut: status.loggedIn == false, update: update,
            canUpdate: status.installed, isUsable: status.installed && status.usable,
            models: status.models)
    }

    private func signInText(_ status: AgentStatus) -> String {
        switch status.loggedIn {
        case true?:
            guard let ends = status.loginExpiresAt else { return "Signed in" }
            guard ends > now else { return "Sign-in ended" }
            return "Signed in · ends in " + Age.format(from: now, to: ends)
        case false?: return "Signed out"
        case nil: return "Sign-in unknown"
        }
    }

    // MARK: Defaults

    /// nil follows the host's default agent.
    public func setDefaultAgent(_ agent: AgentKind?) {
        defaultAgentSetting = agent
        sessionDefaults?.save(defaultAgent: agent)
    }

    /// nil follows the host's default model; an effort the new model does not take is dropped.
    public func setDefaultModel(_ model: String?, for agent: AgentKind) {
        let effort = agentDefaults[agent]?.effort.flatMap { agents.efforts(of: agent, model: model).contains($0) ? $0 : nil }
        saveAgentDefaults(ModelChange(model: model, effort: effort), for: agent)
    }

    public func setDefaultEffort(_ effort: String?, for agent: AgentKind) {
        saveAgentDefaults(ModelChange(model: agentDefaults[agent]?.model, effort: effort), for: agent)
    }

    private func saveAgentDefaults(_ choice: ModelChange, for agent: AgentKind) {
        agentDefaults[agent] = choice
        sessionDefaults?.save(model: choice.model, effort: choice.effort, for: agent)
    }

    /// The efforts Settings offers for the agent's default model.
    public func defaultEfforts(for agent: AgentKind) -> [String] {
        agents.efforts(of: agent, model: agentDefaults[agent]?.model)
    }

    /// What an update is doing, for its button: nil when idle.
    public func updateStatus(of agent: AgentKind) -> String? {
        guard let progress = agents.updates[agent] else { return nil }
        let text: String
        switch progress.phase {
        case .started: text = "Updating…"
        case .succeeded: text = "Updated"
        case .failed: text = "Update failed"
        case .unknown: text = "Update in progress"
        }
        return progress.message.map { text + " — " + $0 } ?? text
    }
}
