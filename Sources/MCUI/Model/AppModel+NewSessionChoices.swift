import Foundation
import MCProtocol

/// The New session panel's agent step, its collapsed Options (model and effort) and its
/// resume mode.
extension AppModel {
    // MARK: Agent

    /// The agents New session offers: the usable ones, Claude first; Claude alone while the
    /// host has not said.
    public var newSessionAgents: [AgentKind] {
        let usable = agents.usableAgents.filter { $0 != .unknown }
        return usable.isEmpty ? [.claude] : usable
    }

    /// The agent step shows only when there is a choice.
    var showsAgentStep: Bool {
        newSessionAgents.count >= 2
    }

    /// The agent preselected: Settings' default when usable, else the host's, else Claude.
    var preferredAgent: AgentKind {
        let offered = newSessionAgents
        if let chosen = defaultAgentSetting, offered.contains(chosen) {
            return chosen
        }
        let host = agents.hostDefaultAgent
        return offered.contains(host) ? host : offered[0]
    }

    /// The panel opens on the preferred agent, the Options closed and at their defaults.
    func resetNewSessionChoices() {
        newSessionAgent = preferredAgent
        isNewSessionOptionsOpen = false
        resetModelChoice()
        newSessionConversationId = nil
    }

    private func resetModelChoice() {
        newSessionModel = nil
        newSessionEffort = nil
    }

    /// Choosing an agent (a click or 1–2) moves to permissions.
    public func chooseAgent(_ agent: AgentKind) {
        selectAgent(agent)
        goToNewSessionStep(.permissions)
    }

    func pickAgent(at index: Int) {
        let offered = newSessionAgents
        guard offered.indices.contains(index) else { return }
        chooseAgent(offered[index])
    }

    func moveAgent(by offset: Int) {
        if let agent = Self.step(newSessionAgents, from: newSessionAgent, by: offset) {
            selectAgent(agent)
        }
        ensureFolderTrust()
    }

    /// Another agent has other models: the Options go back to its defaults.
    private func selectAgent(_ agent: AgentKind) {
        guard agent != newSessionAgent else { return }
        newSessionAgent = agent
        resetModelChoice()
    }

    // MARK: Options

    public func toggleNewSessionOptions() {
        isNewSessionOptionsOpen.toggle()
    }

    /// nil goes back to the default.
    public func chooseNewSessionModel(_ model: String?) {
        newSessionModel = model
        if let effort = newSessionEffort, !agents.efforts(of: newSessionAgent, model: model ?? defaultModel).contains(effort) {
            newSessionEffort = nil
        }
    }

    public func chooseNewSessionEffort(_ effort: String?) {
        newSessionEffort = effort
    }

    /// Settings' model for the chosen agent, when the host still offers it.
    var defaultModel: String? {
        let model = agentDefaults[newSessionAgent]?.model
        return agents.models(of: newSessionAgent).contains { $0.id == model } ? model : nil
    }

    /// Settings' effort for the chosen agent, when the model takes it.
    var defaultEffort: String? {
        let effort = agentDefaults[newSessionAgent]?.effort

        return effort.flatMap { agents.efforts(of: newSessionAgent, model: defaultModel).contains($0) ? $0 : nil }
    }

    /// What `startSession` carries: the Options' choice, else Settings', else nil (the
    /// host's own defaults).
    var newSessionLaunchChoice: (model: String?, effort: String?) {
        (newSessionModel ?? defaultModel, newSessionEffort ?? defaultEffort)
    }

    /// The Options row's summary: "Default model · default effort", or the choices, and
    /// "own worktree" when the session gets one.
    public var newSessionOptionsSummary: String {
        let choice = newSessionLaunchChoice
        let model = agents.modelLabel(choice.model, agent: newSessionAgent) ?? "Default model"
        let effort = choice.effort.map { $0.capitalized + " effort" } ?? "default effort"
        let worktree = git.separateWorktree && newSessionProjectPath.map(isGitProject) != false
        return model + " · " + effort + (worktree ? " · own worktree" : "")
    }

    /// The efforts the Options offer for the model they would start.
    public var newSessionEfforts: [String] {
        agents.efforts(of: newSessionAgent, model: newSessionLaunchChoice.model)
    }

    // MARK: Start

    /// Starts a session in a scanned project. The L1 protocol's `startSession` carries no
    /// agent (C2 adds it); the agent chosen here is passed on once it does.
    public func startSession(
        projectPath: String, prompt: String?, permissionMode: PermissionMode = .rules, agent: AgentKind = .claude,
        model: String? = nil, effort: String? = nil, isolation: SessionIsolation = .sameCheckout,
        origin: StartOrigin? = nil, title: String? = nil
    ) {
        let path = projectPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return }
        let text = prompt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let sent = text.isEmpty ? nil : text
        awaitingStart = (path, clock())
        // Claude and the same checkout are what a host that knows neither field does; the proof
        // signs the isolation as it is sent.
        let sentIsolation: SessionIsolation? = isolation == .worktree ? .worktree : nil
        sendStart(
            projectPath: path, mode: permissionMode, agent: agent, prompt: sent, conversationId: nil,
            isolation: sentIsolation, model: model, effort: effort, declined: startDeclined
        ) { proof in
            .startSession(
                projectPath: path, prompt: sent, permissionMode: permissionMode,
                agent: agent == .claude ? nil : agent, model: model, effort: effort,
                isolation: sentIsolation, proof: proof, origin: origin, title: title)
        }
    }

    // MARK: Resume

    /// Opens the panel in resume mode (on `projectPath` when given) at its conversations.
    public func beginResume(projectPath: String? = nil) {
        beginNewSession()
        if let projectPath {
            newSessionProjectPath = projectPath
        }
        setNewSessionMode(.resume)
        if projectPath != nil {
            goToNewSessionStep(.conversation)
        }
    }

    public func setNewSessionMode(_ mode: NewSessionMode) {
        guard mode != newSessionMode, !newSessionStarting else { return }
        newSessionMode = mode
        newSessionError = nil
        newSessionStartFailure = nil
        newSessionConversationId = nil
        goToNewSessionStep(.project)
    }

    /// The highlighted project's saved conversations, newest first.
    public var newSessionConversations: [ConversationSummary] {
        newSessionProjectPath.flatMap { agents.conversations[$0] } ?? []
    }

    public var isLoadingConversations: Bool {
        newSessionProjectPath.map { agents.loadingConversations.contains($0) } ?? false
    }

    /// The highlighted conversation, else the newest.
    var newSessionConversation: ConversationSummary? {
        let items = newSessionConversations
        return items.first { $0.id == newSessionConversationId } ?? items.first
    }

    /// Asks the host for the project's conversations (each time: new ones appear).
    func loadConversations() {
        guard let path = newSessionProjectPath, connection == .connected else { return }
        agents.markLoadingConversations(path)
        onSend(.listConversations(projectPath: path))
    }

    func moveConversationHighlight(by offset: Int) {
        let ids = newSessionConversations.map(\.id)
        newSessionConversationId = Self.step(ids, from: newSessionConversation?.id, by: offset)
        ensureFolderTrust()
    }

    /// A click on a conversation resumes it.
    public func chooseConversation(_ id: String) {
        newSessionConversationId = id
        submitNewSession()
    }
}
