import Foundation
import MCProtocol
import Observation

/// What the host says about its coding agents and the sessions' lifecycle: the inventory,
/// each session's model, effort and restart state, saved conversations per project, the
/// sign-in in progress and agent updates. Filled only by `apply(_:)` from server messages
/// (and the few local marks the intents set while a request is on its way).
@MainActor
@Observable
public final class AgentStore {
    /// Display limits, in Characters, for host-provided text.
    public enum Limits {
        public static let reason = 200
        public static let prompt = 140
        public static let label = 40
        public static let version = 40
    }

    /// Claude first, then Codex, then anything newer.
    public internal(set) var inventory: [AgentStatus] = []
    /// The latest lifecycle state per session id.
    public internal(set) var lifecycles: [String: SessionLifecycleState] = [:]
    /// Resumable conversations per project path, newest first.
    public internal(set) var conversations: [String: [ConversationSummary]] = [:]
    /// Projects whose conversations were asked for and have not arrived yet.
    public internal(set) var loadingConversations: Set<String> = []
    /// Model or effort changes sent and not yet confirmed by `sessionLifecycle`.
    public internal(set) var switching: [String: ModelChange] = [:]
    /// Restarts and resumes sent and not yet confirmed.
    public internal(set) var restarting: Set<String> = []
    /// The sign-in in progress (one at a time), if any.
    public internal(set) var login: LoginFlow?
    /// The latest update progress per agent.
    public internal(set) var updates: [AgentKind: AgentUpdateProgress] = [:]

    public init() {}

    // MARK: Reading

    public func status(of agent: AgentKind) -> AgentStatus? {
        inventory.first { $0.agent == agent }
    }

    /// Agents a session can be started with: installed and answering.
    public var usableAgents: [AgentKind] {
        inventory.filter { $0.installed && $0.usable }.map(\.agent)
    }

    /// The host's preselected agent, Claude when it names none.
    public var hostDefaultAgent: AgentKind {
        inventory.first { $0.isDefault && $0.usable }?.agent ?? .claude
    }

    public func models(of agent: AgentKind) -> [AgentModelOption] {
        status(of: agent)?.models ?? []
    }

    /// The model's label ("Opus 5.5"), or the id itself when the host does not list it.
    public func modelLabel(_ id: String?, agent: AgentKind) -> String? {
        id.map { label(ofModel: $0, agent: agent) }
    }

    /// `modelLabel` of an id that is there.
    public func label(ofModel id: String, agent: AgentKind) -> String {
        let label = models(of: agent).first { $0.id == id }?.label ?? id
        return CardText.plain(label, maxLength: Limits.label)
    }

    /// The efforts a model accepts; the union over every model when it is unknown.
    public func efforts(of agent: AgentKind, model: String?) -> [String] {
        let all = models(of: agent)
        if let match = all.first(where: { $0.id == model }) {
            return match.efforts
        }
        var seen: [String] = []
        for effort in all.flatMap(\.efforts) where !seen.contains(effort) {
            seen.append(effort)
        }
        return seen
    }

    // MARK: Server messages

    /// Applies a lifecycle message; false for every other message.
    @discardableResult
    public func apply(_ message: ServerMessage) -> Bool {
        switch message {
        case .agentInventory(let statuses):
            inventory = statuses.sorted { Self.order($0.agent) < Self.order($1.agent) }
        case .conversations(let path, let items):
            conversations[path] = items.sorted { $0.modifiedAt > $1.modifiedAt }
            loadingConversations.remove(path)
        case .sessionLifecycle(let state):
            applyLifecycle(state)
        case .loginPrompt(let agent, let url, let userCode, let expiresAt):
            // Nothing is ever typed back. A device code comes only from a Studio from before
            // structured sessions (`codex login --device-auth`): it is shown to enter on the page.
            let prompt = LoginPrompt(link: LoginLink(url), userCode: LoginPrompt.cleanCode(userCode), expiresAt: expiresAt)
            login = LoginFlow(agent: agent, origin: login?.origin ?? .session, phase: .prompt(prompt))
        case .signInTerminal(let agent, let window):
            guard let flow = login, flow.agent == agent, flow.phase == .terminal(.opening) else { return true }
            // Only the window the agent's sign-in runs in is ever attached to.
            login = window == LoginFlow.windowName(agent)
                ? flow.with(phase: .terminal(.open(window: window)))
                : flow.with(phase: .failed("The Studio named another window, so it isn’t shown."))
        case .loginCompleted(let agent):
            guard let flow = login, flow.agent == agent else { return true }
            login = flow.with(phase: .succeeded)
        case .loginFailed(let agent, let reason):
            guard let flow = login, flow.agent == agent else { return true }
            login = flow.with(phase: .failed(CardText.plain(reason, maxLength: Limits.reason)))
        case .agentUpdate(let agent, let phase, let text):
            updates[agent] = AgentUpdateProgress(phase: phase, message: text.map { CardText.plain($0, maxLength: Limits.reason) })
        default:
            return false
        }
        return true
    }

    /// A state that is not busy confirms (or ends) any switch, restart or resume in flight.
    private func applyLifecycle(_ state: SessionLifecycleState) {
        lifecycles[state.sessionId] = state
        guard !state.busy else { return }
        switching[state.sessionId] = nil
        restarting.remove(state.sessionId)
    }

    /// An error from the host ends every request still waiting on it (its toast explains).
    func requestFailed() {
        switching = [:]
        restarting = []
        loadingConversations = []
        if let flow = login, flow.awaitsHost {
            login = flow.with(phase: .failed("The host refused the sign-in."))
        }
    }

    /// The host's structured error: only the request it answers stops waiting.
    func requestFailed(_ subject: HostErrorSubject) {
        switch subject.request {
        case RequestName.setSessionModel?:
            if let sessionId = subject.sessionId { switching[sessionId] = nil }
        case RequestName.restartSession?:
            if let sessionId = subject.sessionId { restarting.remove(sessionId) }
        case RequestName.listConversations?:
            if let path = subject.path { loadingConversations.remove(path) }
        case RequestName.beginLogin?, RequestName.openSignInTerminal?:
            if let flow = login, flow.agent.rawValue == subject.itemId, flow.awaitsHost {
                login = flow.with(phase: .failed("The host refused the sign-in."))
            }
        case RequestName.updateAgent?:
            if let agent = subject.itemId.flatMap(AgentKind.init(rawValue:)) { cancelUpdating(agent) }
        default:
            return
        }
    }

    /// Lifecycle states of sessions that no longer exist are dropped.
    func keepLifecycles(of ids: Set<String>) {
        lifecycles = lifecycles.filter { ids.contains($0.key) }
        switching = switching.filter { ids.contains($0.key) }
        restarting = restarting.filter { ids.contains($0) }
    }

    // MARK: Local marks (set by the intents)

    func markSwitching(_ sessionId: String, _ change: ModelChange) {
        switching[sessionId] = change
    }

    func markRestarting(_ sessionId: String) {
        restarting.insert(sessionId)
    }

    func markLoadingConversations(_ path: String) {
        loadingConversations.insert(path)
    }

    /// Codex asks the host for its page at once; Claude waits for "Open sign-in in terminal".
    func startLogin(_ agent: AgentKind, origin: LoginOrigin) {
        login = LoginFlow(agent: agent, origin: origin, phase: agent == .claude ? .terminal(.ready) : .starting)
    }

    func markTerminalOpening() {
        guard let flow = login, flow.phase == .terminal(.ready) else { return }
        login = flow.with(phase: .terminal(.opening))
    }

    /// The opening was declined here (no Touch ID): the button is offered again.
    func markTerminalReady() {
        guard let flow = login, flow.phase == .terminal(.opening) else { return }
        login = flow.with(phase: .terminal(.ready))
    }

    func setLoginOpening(_ opening: LoginOpening) {
        guard let flow = login else { return }
        login = flow.with(opening: opening)
    }

    func endLogin() {
        login = nil
    }

    func markUpdating(_ agent: AgentKind) {
        updates[agent] = AgentUpdateProgress(phase: .started, message: nil)
    }

    /// An update that was not sent, or that the host refused before it began: the button
    /// can be used again.
    func cancelUpdating(_ agent: AgentKind) {
        guard updates[agent]?.phase == .started else { return }
        updates[agent] = nil
    }

    static func order(_ agent: AgentKind) -> Int {
        switch agent {
        case .claude: 0
        case .codex: 1
        case .unknown: 2
        }
    }
}

/// A model or effort change sent for a session.
public struct ModelChange: Equatable, Sendable {
    public let model: String?
    public let effort: String?
}

/// The latest `agentUpdate` for an agent.
public struct AgentUpdateProgress: Equatable, Sendable {
    public let phase: AgentUpdatePhase
    public let message: String?
}
