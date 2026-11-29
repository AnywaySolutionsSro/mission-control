import Foundation
import MCProtocol

/// Agent lifecycle requests, the inventory and the per-session lifecycle state clients see.
extension HostEngine {
    /// `StopFailure.error` values that mean the agent must sign in again.
    static let signInErrors: Set<String> = ["authentication_failed", "oauth_org_not_allowed"]
    /// Lines from the bottom of a pane searched for a sign-in error.
    static let signInScanLines = 15

    func handleLifecycle(_ message: ClientMessage) async -> [ServerMessage] {
        guard let lifecycle else { return [.error("agent management not available")] }
        switch message {
        case .listAgents:
            await refreshInventory(lifecycle)
            return [.agentInventory(lifecycleRuntime.inventory)]
        case .listConversations(let projectPath):
            guard let project = scanProjects().first(where: { $0.path == projectPath }) else {
                return [.error(HostErrorText.unknownProject)]
            }
            return [.conversations(projectPath: project.path, items: lifecycle.conversations.list(projectPath: project.path))]
        case .setSessionModel(let sessionId, let model, let effort):
            return await setSessionModel(sessionId, model: model, effort: effort, lifecycle)
        case .restartSession(let sessionId):
            return await restartSession(sessionId, lifecycle)
        case .resumeConversation(let projectPath, let agent, let conversationId, let mode, let model, let effort, _):
            let request = ResumeRequest(
                projectPath: projectPath, agent: agent, conversationId: conversationId, mode: mode ?? .rules,
                model: model, effort: effort)
            return await resumeConversation(request, lifecycle)
        case .beginLogin(let agent, _):
            return await beginLogin(agent, lifecycle)
        case .submitLoginCode(let agent, let code):
            return await submitLoginCode(agent, code: code, lifecycle)
        case .cancelLogin(let agent):
            return await cancelLogin(agent, lifecycle)
        case .openSignInTerminal(let agent, _):
            return await handleOpenSignInTerminal(agent, lifecycle)
        case .updateAgent(let agent):
            return await updateAgent(agent, lifecycle)
        default:
            return []
        }
    }

    // MARK: Model and effort

    /// The client's model and effort, or (when it sent neither) the host's defaults for
    /// `agent`. Defaults that no longer validate are dropped, never passed on.
    func launchChoice(
        for agent: AgentKind, model: String?, effort: String?
    ) async -> Result<LaunchChoice, LifecycleFailure> {
        let catalog = await catalog(for: agent)
        guard model == nil, effort == nil else { return catalog.validate(model: model, effort: effort) }
        let defaults = config.defaults(for: agent)
        guard case .success(let choice) = catalog.validate(model: defaults.model, effort: defaults.effort) else {
            log("host: the default \(agent.rawValue) model or effort is not available; using the agent's own")
            return .success(LaunchChoice())
        }
        return .success(choice)
    }

    func catalog(for agent: AgentKind) async -> ModelCatalog {
        await lifecycle?.inventory.catalog(for: agent) ?? .curated(for: agent)
    }

    /// Stores how a session was launched (best effort: a restart then uses the defaults).
    func recordLaunch(of session: SessionInfo, conversationId: String?, choice: LaunchChoice) async {
        let version = await lifecycle?.inventory.probe(session.agent)?.version
        // A Codex session's thread id comes from its first hook, which may already be here.
        saveLaunch(SessionLaunch(
            sessionId: session.id, conversationId: conversationId ?? storedLaunch(session.id).conversationId,
            model: choice.model, effort: choice.effort,
            launchedVersion: version?.description))
        await announceLifecycle(of: session)
    }

    func saveLaunch(_ launch: SessionLaunch) {
        do {
            try store.saveLaunch(launch)
        } catch {
            log("host: storing how session \(launch.sessionId) was launched failed: \(error)")
        }
    }

    func storedLaunch(_ sessionId: String) -> SessionLaunch {
        ((try? store.launch(sessionId: sessionId)) ?? nil) ?? SessionLaunch(sessionId: sessionId)
    }

    /// The conversation a session runs, as its agent's SessionStart hook reports it: Claude's
    /// session id (it changes on `/clear` and fork) or the Codex thread.
    func noteConversation(of sessionId: String, conversationId raw: String) {
        guard let id = LaunchFlags.conversationId(raw) else { return }
        var launch = storedLaunch(sessionId)
        guard launch.conversationId != id else { return }
        launch.conversationId = id
        saveLaunch(launch)
    }

    // MARK: Session state

    /// The stored sessions (of `agent`); none when the store fails, which is logged.
    func storedSessions(of agent: AgentKind? = nil) -> [SessionInfo] {
        do {
            return try store.sessions().filter { agent == nil || $0.agent == agent }
        } catch {
            log("host: reading the sessions failed: \(error)")
            return []
        }
    }

    /// A session that may be restarted or switched: no turn running, nothing in progress.
    func isSettled(_ session: SessionInfo) -> Bool {
        session.status != .working && session.status != .waitingOnMe && !lifecycleRuntime.busy.contains(session.id)
    }

    func lifecycleState(of session: SessionInfo) async -> SessionLifecycleState {
        let launch = storedLaunch(session.id)
        let installed = await lifecycle?.inventory.probe(session.agent)?.version
        let launched = launch.launchedVersion.flatMap(AgentVersion.parse)
        return SessionLifecycleState(
            sessionId: session.id, needsLogin: lifecycleRuntime.needsLogin.contains(session.id),
            model: launch.model, effort: launch.effort,
            restartAvailable: launched.flatMap { launched in installed.map { launched < $0 } } ?? false,
            busy: lifecycleRuntime.busy.contains(session.id))
    }

    /// Sends the session's state when it differs from what clients last heard.
    func announceLifecycle(of session: SessionInfo) async {
        let state = await lifecycleState(of: session)
        guard lifecycleRuntime.sessions[session.id] != state else { return }
        lifecycleRuntime.sessions[session.id] = state
        broadcast(.sessionLifecycle(state))
    }

    func announceLifecycle(of sessionIds: [String]) async {
        for id in sessionIds {
            if let session = try? session(id) { await announceLifecycle(of: session) }
        }
    }

    /// A removed session's in-memory lifecycle state.
    func forgetLifecycle(of sessionId: String) {
        lifecycleRuntime.sessions[sessionId] = nil
        lifecycleRuntime.needsLogin.remove(sessionId)
    }

    func setBusy(_ busy: Bool, _ session: SessionInfo) async {
        if busy { lifecycleRuntime.busy.insert(session.id) } else { lifecycleRuntime.busy.remove(session.id) }
        await announceLifecycle(of: session)
    }

    /// What a new subscriber needs after its snapshot: the inventory and the lifecycle
    /// state of every session that still exists.
    func lifecycleGreeting() -> [ServerMessage] {
        let live = Set(storedSessions().map(\.id))
        let states = lifecycleRuntime.sessions.values.filter { live.contains($0.sessionId) }
            .sorted { $0.sessionId < $1.sessionId }
        let inventory = lifecycleRuntime.inventory
        return (inventory.isEmpty ? [] : [.agentInventory(inventory)]) + states.map { .sessionLifecycle($0) }
    }

    // MARK: Inventory

    func agentStatuses(_ probes: [AgentProbe]) -> [AgentStatus] {
        probes.map { probe in
            let defaults = config.defaults(for: probe.agent)
            return AgentStatus(
                agent: probe.agent, installed: probe.installed, usable: probe.usable, path: probe.path,
                version: probe.version?.description, loggedIn: probe.loggedIn, loginExpiresAt: probe.loginExpiresAt,
                updateAvailable: probe.updateAvailable, latestVersion: probe.latestVersion?.description,
                models: probe.catalog.models, defaultModel: defaults.model, defaultEffort: defaults.effort,
                isDefault: (config.defaultAgent ?? .claude) == probe.agent)
        }
    }

    /// Probes every agent, flags or clears sign-in per agent, and announces what changed.
    func refreshInventory(_ lifecycle: AgentLifecycle) async {
        let before = await lifecycle.inventory.current()
        let probes = await lifecycle.inventory.refresh()
        for probe in probes {
            let previous = before.first { $0.agent == probe.agent }?.loggedIn
            if probe.loggedIn == false {
                flagSignIn(of: probe.agent)
            } else if probe.loggedIn == true, previous == false {
                clearSignIn(of: probe.agent)
            }
        }
        await announceInventory(lifecycle)
    }

    func announceInventory(_ lifecycle: AgentLifecycle) async {
        let statuses = agentStatuses(await lifecycle.inventory.current())
        if statuses != lifecycleRuntime.inventory {
            lifecycleRuntime.inventory = statuses
            broadcast(.agentInventory(statuses))
        }
        await announceLifecycle(of: storedSessions().map(\.id))
    }

    // MARK: Sign-in detection

    func flagSignIn(of agent: AgentKind, only sessionIds: Set<String>? = nil) {
        for session in storedSessions(of: agent) where sessionIds?.contains(session.id) ?? true {
            lifecycleRuntime.needsLogin.insert(session.id)
        }
    }

    func clearSignIn(of agent: AgentKind) {
        lifecycleRuntime.needsLogin.subtract(storedSessions(of: agent).map(\.id))
    }

    /// Claude's `StopFailure` with a sign-in error flags the session and the agent.
    func noteStopFailure(_ envelope: HookEnvelope) async {
        guard let lifecycle, let error = envelope.payload["error"]?.stringValue, Self.signInErrors.contains(error),
              let session = try? session(envelope.sessionId)
        else { return }
        log("host: session \(session.id) must sign in again (\(error))")
        flagSignIn(of: session.agent, only: [session.id])
        await lifecycle.inventory.setLoggedIn(session.agent, false)
        await announceInventory(lifecycle)
    }

    /// Looks for the agents' sign-in errors at the bottom of every session's screen.
    func scanForSignInErrors(_ lifecycle: AgentLifecycle) async {
        for session in storedSessions() where !lifecycleRuntime.needsLogin.contains(session.id) {
            guard let screen = try? await tmux.capture(name: session.name, lines: Self.signInScanLines),
                  SignInErrors.matches(agent: session.agent, screen: screen)
            else { continue }
            log("host: session \(session.id) shows a sign-in error")
            flagSignIn(of: session.agent, only: [session.id])
            await lifecycle.inventory.setLoggedIn(session.agent, false)
        }
        await announceInventory(lifecycle)
    }

    // MARK: Maintenance

    /// Every `inventoryInterval`: probe the agents and scan the screens, in the background.
    func lifecycleTick() {
        guard let lifecycle, !lifecycleRuntime.probing else { return }
        let now = clock()
        if let last = lifecycleRuntime.lastProbe, now.timeIntervalSince(last) < lifecycle.timing.inventoryInterval {
            return
        }
        lifecycleRuntime.lastProbe = now
        lifecycleRuntime.probing = true
        Task {
            await self.refreshInventory(lifecycle)
            await self.scanForSignInErrors(lifecycle)
            self.finishProbe()
        }
    }

    private func finishProbe() {
        lifecycleRuntime.probing = false
    }
}

/// The agents' "sign in again" texts (research lifecycle.md §7.1).
enum SignInErrors {
    static let claude = [
        "Please run /login", "Not logged in", "Login expired", "reached its time limit", "OAuth token revoked",
        "OAuth token has expired",
    ]
    static let codex = [
        "could not be refreshed", "sign in again", "re-run codex login", "Not logged in", "Sign in with ChatGPT",
    ]

    static func matches(agent: AgentKind, screen: String) -> Bool {
        let texts: [String]
        switch agent {
        case .claude: texts = claude
        case .codex: texts = codex
        case .unknown: return false
        }
        return texts.contains { screen.contains($0) }
    }
}
