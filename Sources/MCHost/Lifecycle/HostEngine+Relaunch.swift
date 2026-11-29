import Foundation
import MCProtocol

struct ResumeRequest: Sendable, Equatable {
    let projectPath: String
    let agent: AgentKind
    let conversationId: String
    let mode: PermissionMode
    let model: String?
    let effort: String?
}

/// Restart, resume and model changes (research lifecycle.md §4, §7.3, §7.5). A restart
/// keeps the conversation: Claude re-execs itself with `/restart`; otherwise the agent is
/// asked to exit and its pane runs the resume command line with every launch flag again.
///
/// Every command here is typed by the host, with an Enter. It is typed only into an idle
/// session whose pane shows its agent's prompt right then (`typeCommand`): on any other
/// screen the Enter would answer whatever dialog is there.
extension HostEngine {
    static let notAtPromptReason = "the session is not waiting at its prompt"
    static let notIdleReason = "the session is not idle"

    /// Types `text` and Enter into `session` (one `withSettledSession` let through), if
    /// its screen, read just before, shows the agent's prompt. Otherwise nothing is typed.
    func typeCommand(_ text: String, into session: SessionInfo) async throws {
        let agent = session.agent
        do {
            try await tmux.sendCommand(name: session.name, text: text) { IdlePrompt.isShowing($0, agent: agent) }
        } catch TmuxError.screenNotReady {
            throw LifecycleFailure(Self.notAtPromptReason)
        }
    }

    // MARK: Restart

    func restartSession(_ sessionId: String, _ lifecycle: AgentLifecycle) async -> [ServerMessage] {
        await withSettledSession(sessionId) { session in
            try await self.restart(session, lifecycle)
        }
    }

    /// Claude: `/restart` in place (same id, same flags, applies an installed update).
    /// Codex: quit, then `codex resume <thread>` with all flags.
    func restart(_ session: SessionInfo, _ lifecycle: AgentLifecycle) async throws {
        var launch = storedLaunch(session.id)
        if session.agent == .codex {
            let command = try await codexResumeCommand(session, launch, lifecycle)
            try await relaunch(session, exit: "/quit", command: command, lifecycle)
        } else {
            try await typeCommand("/restart", into: session)
        }
        launch.launchedVersion = await lifecycle.inventory.probe(session.agent)?.version?.description
        saveLaunch(launch)
    }

    // MARK: Model and effort

    func setSessionModel(
        _ sessionId: String, model: String?, effort: String?, _ lifecycle: AgentLifecycle
    ) async -> [ServerMessage] {
        guard model != nil || effort != nil else { return [.error("nothing to change")] }
        return await withSettledSession(sessionId) { session in
            var launch = self.storedLaunch(session.id)
            let catalog = await self.catalog(for: session.agent)
            // Codex needs a model in its command; an effort alone keeps the current one.
            let wanted = session.agent == .codex ? (model ?? launch.model) : model
            guard session.agent != .codex || wanted != nil else { throw LifecycleFailure("choose a model too") }
            guard case .success(let choice) = catalog.validate(model: wanted, effort: effort) else {
                throw LifecycleFailure("unknown model or effort")
            }
            let next = LaunchChoice(model: choice.model ?? launch.model, effort: choice.effort ?? launch.effort)
            if session.agent == .codex {
                try await self.typeCommand(Self.codexModelCommand(next), into: session)
            } else {
                try await self.switchClaude(session, launch: launch, to: next, modelChanged: model != nil, lifecycle)
            }
            launch.model = next.model
            launch.effort = next.effort
            self.saveLaunch(launch)
        }
    }

    /// `/model <slug> --reasoning=<level>`: session-only in Codex, validated by it again.
    static func codexModelCommand(_ choice: LaunchChoice) -> String {
        "/model " + (choice.model ?? "") + (choice.effort.map { " --reasoning=" + $0 } ?? "")
    }

    /// A new model needs a restart with `--model` (typing `/model` would save it as the
    /// user's default). A new effort goes through the slider, else a restart with `--effort`.
    private func switchClaude(
        _ session: SessionInfo, launch: SessionLaunch, to next: LaunchChoice, modelChanged: Bool,
        _ lifecycle: AgentLifecycle
    ) async throws {
        if !modelChanged, let effort = next.effort {
            let settle = lifecycle.timing.settle
            let applied = try await tmux.withKeyboard(name: session.name) { keyboard in
                try await ClaudeEffortSlider.apply(effort, keyboard: keyboard, settle: settle)
            }
            if applied { return }
            log("host: the effort slider of session \(session.id) did not answer; restarting with --effort")
        }
        guard let conversation = launch.conversationId else { throw LifecycleFailure("this session cannot be restarted") }
        let command = LaunchFlags.claudeResume(
            claudePath: config.claudePath, conversationId: conversation, settings: try paths.settingsURL(sessionId: session.id),
            mode: session.permissionMode, choice: next)
        try await relaunch(session, exit: "/exit", command: command, lifecycle)
    }

    // MARK: Resume

    func resumeConversation(_ request: ResumeRequest, _ lifecycle: AgentLifecycle) async -> [ServerMessage] {
        guard request.agent == .claude || request.agent == .codex else { return [.error("unknown agent")] }
        guard let conversation = LaunchFlags.conversationId(request.conversationId) else {
            return [.error("invalid conversation")]
        }
        guard let project = scanProjects().first(where: { $0.path == request.projectPath }) else {
            return [.error(HostErrorText.unknownProject)]
        }
        // Only a conversation of this project, as listed: never an arbitrary id.
        guard lifecycle.conversations.contains(agent: request.agent, projectPath: project.path, id: conversation) else {
            return [.error("unknown conversation")]
        }
        guard ((try? store.session(conversationId: conversation)) ?? nil) == nil,
              ((try? session(conversation)) ?? nil) == nil
        else { return [.error("conversation already open")] }
        let choice: LaunchChoice
        switch await launchChoice(for: request.agent, model: request.model, effort: request.effort) {
        case .success(let checked): choice = checked
        case .failure(let failure): return [.error(failure.message)]
        }
        // A Claude session keeps its conversation's id as ours, as a new one does.
        let id = request.agent == .claude ? conversation : UUID().uuidString.lowercased()
        let session = SessionInfo(
            id: id, name: SessionNaming.name(project: project.name, id: id), projectPath: project.path, status: .idle,
            lastActivity: clock(), task: nil, agent: request.agent, permissionMode: request.mode)
        return await launchResumed(session, conversation: conversation, choice: choice, lifecycle)
    }

    private func launchResumed(
        _ session: SessionInfo, conversation: String, choice: LaunchChoice, _ lifecycle: AgentLifecycle
    ) async -> [ServerMessage] {
        do {
            let launch = SessionLaunch(
                sessionId: session.id, conversationId: conversation, model: choice.model, effort: choice.effort)
            let command: [String]
            if session.agent == .codex {
                command = try await codexResumeCommand(session, launch, lifecycle)
            } else {
                let settings = try paths.writeSettings(try WorkerSettings.make(hookBinary: hookBinary), sessionId: session.id)
                command = LaunchFlags.claudeResume(
                    claudePath: config.claudePath, conversationId: conversation, settings: settings,
                    mode: session.permissionMode, choice: choice)
            }
            try store.upsert(session)
            do {
                try emit(.sessionUpdated(session))
                try await tmux.start(
                    name: session.name, cwd: URL(fileURLWithPath: session.projectPath),
                    env: await sessionEnvironment(session), command: command)
            } catch {
                try? await tmux.kill(name: session.name)
                try? store.removeSession(id: session.id)
                try? emit(.sessionRemoved(id: session.id))
                throw error
            }
            watchLaunch(of: session)
            await recordLaunch(of: session, conversationId: conversation, choice: choice)
            return []
        } catch let failure as LifecycleFailure {
            paths.removeSettings(sessionId: session.id)
            return [.error(failure.message)]
        } catch {
            paths.removeSettings(sessionId: session.id)
            log("host: resuming a conversation failed: \(error)")
            return [.error("could not resume the conversation")]
        }
    }

    // MARK: Helpers

    /// What a resumed or restarted session's process gets, as when it first started: what
    /// its agent reads (Claude's plan tools), its id, the hook socket and the login PATH.
    func sessionEnvironment(_ session: SessionInfo) async -> [String: String] {
        var env = session.agent == .claude ? ClaudeCommand.environment : [:]
        env["MC_SESSION_ID"] = session.id
        env["MC_HOOK_SOCKET"] = paths.hookSocket.path
        env["PATH"] = await cleanedSessionPath()
        return env
    }

    /// The `PATH` every session gets, new, resumed or restarted: the login shell's, without
    /// what must not be on it (`SessionPath.cleaned`); nil leaves tmux's own.
    func cleanedSessionPath() async -> String? {
        await sessionPath().map { SessionPath.cleaned($0) }
    }

    func codexResumeCommand(
        _ session: SessionInfo, _ launch: SessionLaunch, _ lifecycle: AgentLifecycle
    ) async throws -> [String] {
        guard let thread = launch.conversationId else { throw LifecycleFailure("this session cannot be restarted") }
        guard let codex = await lifecycle.inventory.probe(.codex)?.path else {
            throw LifecycleFailure("Codex is not installed")
        }
        let request = CodexLaunchRequest(
            codexPath: codex, hookBinary: hookBinary, projectPath: checkoutRoot(of: session).path,
            mode: session.permissionMode)
        guard let base = try lifecycle.codexLaunch(request) else {
            throw LifecycleFailure("Codex sessions are not available on this host")
        }
        return LaunchFlags.codexResume(launch: base, threadId: thread, choice: launch.choice)
    }

    /// Asks the agent to exit (`exit` typed), waits for its pane to die, then runs
    /// `command` in the same pane. An agent that does not exit in time is replaced anyway.
    func relaunch(
        _ session: SessionInfo, exit: String, command: [String], _ lifecycle: AgentLifecycle
    ) async throws {
        let timing = lifecycle.timing
        try await tmux.setRemainOnExit(name: session.name, true)
        do {
            try await typeCommand(exit, into: session)
        } catch {
            // Nothing was typed: the pane goes back to ending with its agent.
            try? await tmux.setRemainOnExit(name: session.name, false)
            throw error
        }
        var exited = false
        for _ in 0..<timing.exitPolls where !exited {
            try? await lifecycle.sleep(timing.exitPoll)
            exited = (try? await tmux.paneIsDead(name: session.name)) == true
        }
        if !exited { log("host: session \(session.id) did not exit in time; replacing it") }
        // In the folder it ran in: its worktree, when it has one.
        try await tmux.respawn(
            name: session.name, cwd: checkoutRoot(of: session),
            env: await sessionEnvironment(session), command: command)
        try? await tmux.setRemainOnExit(name: session.name, false)
        // An exit that still reached `sessionEnded` must not reconcile the new process away.
        endedSessions.remove(session.id)
        noteActivity(of: session.id)
    }

    /// Runs `body` for a known, idle session, marked busy meanwhile.
    func withSettledSession(
        _ sessionId: String, _ body: @escaping (SessionInfo) async throws -> Void
    ) async -> [ServerMessage] {
        let found: SessionInfo?
        do {
            found = try session(sessionId)
        } catch {
            return [.error(HostErrorText.storeFailure)]
        }
        guard let session = found else { return [.error(HostErrorText.unknownSession)] }
        guard isSettled(session) else { return [.error("session is busy")] }
        guard session.status == .idle else { return [.error(Self.notIdleReason)] }
        // Flagged as needing the user (a screen nobody recognised, a trust question, a
        // Codex session before its first hook): the host types nothing into it.
        guard !needsTerminal.contains(session.id), dialogState.trust[session.id] == nil, !awaitsCodexHook(session) else {
            return [.error(Self.notAtPromptReason)]
        }
        await setBusy(true, session)
        let replies: [ServerMessage]
        do {
            try await body(session)
            replies = []
        } catch let failure as LifecycleFailure {
            replies = [.error(failure.message)]
        } catch {
            log("host: changing session \(session.id) failed: \(error)")
            replies = [.error("tmux failed")]
        }
        await setBusy(false, session)
        return replies
    }
}
