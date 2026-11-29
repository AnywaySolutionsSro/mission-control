import Foundation
import MCCore
import MCProtocol

/// Sessions: starting, retiring and removing them, and their status.
extension HostEngine {
    /// What a client asks for in `startSession`, with the defaults of older clients filled in.
    struct NewSession {
        let projectPath: String
        let prompt: String?
        let mode: PermissionMode
        let agent: AgentKind
        let model: String?
        let effort: String?
        let isolation: SessionIsolation
        /// The supervisor proposal it starts, if any.
        var origin: StartOrigin?
        /// The name the user gave it, unchecked (`SessionTitle`).
        var title: String?
    }

    func startSession(_ request: NewSession) async -> [ServerMessage] {
        let (agent, mode) = (request.agent, request.mode)
        let launcher: AgentLauncher
        switch agentLauncher(agent) {
        case .success(let found): launcher = found
        case .failure(let error): return [.error(error.message)]
        }
        let choice: LaunchChoice
        switch await launchChoice(for: agent, model: request.model, effort: request.effort) {
        case .success(let checked): choice = checked
        case .failure(let failure): return [.error(failure.message)]
        }
        let prompt: String?
        switch Self.checkPrompt(request.prompt) {
        case .success(let checked): prompt = checked
        case .failure(let error): return [.error(error.message)]
        }
        let title: String?
        switch SessionTitle.check(request.title) {
        case .success(let checked): title = checked
        case .failure(let refusal): return [.error(refusal.message)]
        }
        // Only a scanned project, matched exactly: never an arbitrary path.
        guard let project = scanProjects().first(where: { $0.path == request.projectPath }) else {
            return [.error(HostErrorText.unknownProject)]
        }
        guard request.isolation != .worktree || project.isGitRepository else { return [.error(Self.worktreeNeedsGit)] }
        if let refusal = await proposalRefusal(request.origin, projectPath: project.path) { return [.error(refusal)] }
        let id = UUID().uuidString.lowercased()
        let name = SessionNaming.name(project: project.name, id: id)
        let session = SessionInfo(
            id: id, name: name, projectPath: project.path, status: .working, lastActivity: clock(),
            task: prompt.map { TextSanitizer.plain($0, maxLength: Self.maxTaskLength) },
            agent: agent, permissionMode: mode, title: title
        )
        var env = Self.agentEnvironment(launcher)
        env["MC_SESSION_ID"] = id
        env["MC_HOOK_SOCKET"] = paths.hookSocket.path
        env["PATH"] = await cleanedSessionPath()
        do {
            // Claude's conversation has the session's id (`--session-id`); Codex names its own,
            // which its first hook reports (`noteConversation`).
            let conversation = agent == .claude ? id : nil
            let launch = AgentLaunch(sessionId: id, mode: mode, prompt: prompt, choice: choice)
            try writeLaunchSettings(launcher, sessionId: id)
            let inProject = try launchCommand(launcher, launch, directory: project.path)
            // The session exists before its hooks can fire; it is rolled back if tmux fails.
            try store.upsert(session)
            do {
                try store.setTitle(title, sessionId: id)
                try emit(.sessionUpdated(session))
                let cwd = try await checkout(for: session, isolation: request.isolation, title: title ?? prompt ?? project.name)
                // An agent told its folder (Codex, `--cd`) is told its worktree.
                let command = cwd.path == project.path ? inProject : try launchCommand(launcher, launch, directory: cwd.path)
                // Recorded before the agent starts, so a session interrupted at once resumes
                // where it ran (its worktree, when it has one).
                saveLaunch(LaunchRecord(
                    sessionId: id, agent: agent, conversationId: conversation, model: choice.model, effort: choice.effort,
                    workingDirectory: cwd.path))
                try await tmux.start(
                    name: name,
                    cwd: cwd,
                    env: env,
                    command: command
                )
                watchLaunch(of: session)
                log("host: started session \(id) (\(agent.rawValue), \(mode.rawValue)) in \(project.name)")
                await recordLaunch(of: session, conversationId: conversation, choice: choice)
                await recordReviewStart(of: session)
                await recordProposalStart(request.origin, sessionId: id, projectPath: project.path)
            } catch {
                // tmux may have created the session before failing: never leave claude running.
                try? await tmux.kill(name: name)
                await git.discardWorktree(of: id)
                try? store.removeSession(id: id)
                try? emit(.sessionRemoved(id: id))
                throw error
            }
            return []
        } catch {
            paths.removeSettings(sessionId: id)
            log("host: starting a session failed: \(error)")
            let worktree = (error as? WorktreeFailure).map { ": " + $0.message } ?? ""
            return [.error("could not start session" + worktree)]
        }
    }

    func retire(_ sessionId: String) async -> [ServerMessage] {
        await withSession(sessionId) { session in
            do {
                try await self.tmux.kill(name: session.name)
            } catch {
                self.log("host: tmux kill failed (session may already be gone): \(error)")
            }
            try await self.remove(session)
            await self.git.sessionEnded(session.id)
        }
    }

    func remove(_ session: SessionInfo) async throws(StoreFailure) {
        needsTerminal.remove(session.id)
        dialogState.forget(session.id)
        codexHooksSeen.remove(session.id)
        await forgetBackground(of: session.id)
        forgetLifecycle(of: session.id)
        lastSeen[session.id] = nil
        do {
            try store.removeSession(id: session.id)
            // Before clients hear of the removal: no timeline push follows it.
            await timeline?.remove(sessionId: session.id)
            paths.removeSettings(sessionId: session.id)
            endedSessions.remove(session.id)
            reviewStarts.remove(session.id)
            await removeAttachments(of: session.id)
            log("host: session \(session.id) removed")
            try emit(.sessionRemoved(id: session.id))
        } catch {
            throw StoreFailure()
        }
    }

    struct StoreFailure: Error {}

    /// Runs `body` for a known session; tmux errors become "tmux failed".
    func withSession(
        _ id: String,
        _ body: (SessionInfo) async throws -> Void
    ) async -> [ServerMessage] {
        let found: SessionInfo?
        do {
            found = try session(id)
        } catch {
            return [.error(HostErrorText.storeFailure)]
        }
        guard let found else { return [.error(HostErrorText.unknownSession)] }
        do {
            try await body(found)
            return []
        } catch is StoreFailure {
            return [.error(HostErrorText.storeFailure)]
        } catch {
            log("host: tmux failed: \(error)")
            return [.error("tmux failed")]
        }
    }

    // MARK: - Sessions

    func session(_ id: String) throws -> SessionInfo? {
        try store.sessions().first { $0.id == id }
    }

    /// The session, after moving it to `status`; `nil` for an unknown session or a store error.
    func setStatus(of sessionId: String, to status: SessionStatus) -> SessionInfo? {
        do {
            guard let session = try session(sessionId) else { return nil }
            try transition(session, to: status)
            return session
        } catch {
            log("host: updating a session failed: \(error)")
            return nil
        }
    }

    func transition(_ session: SessionInfo, to status: SessionStatus) throws {
        guard session.status != status else { return }
        let updated = session.with(status: status, lastActivity: clock())
        try store.upsert(updated)
        log("host: session \(session.id) \(session.status.rawValue) → \(status.rawValue)")
        try emit(.sessionUpdated(updated))
    }

    /// A session waiting on the user goes back to working once nothing of it is pending.
    func settle(sessionId: String) throws {
        guard try !store.pendingDecisions().contains(where: { $0.sessionId == sessionId }),
              let session = try session(sessionId), session.status == .waitingOnMe
        else { return }
        try transition(session, to: .working)
    }
}
