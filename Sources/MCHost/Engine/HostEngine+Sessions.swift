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
        /// The standing grant starting it with its own claim of the brief (`performGranted`); nil for a client's start.
        var grant: UUID?
    }

    static let startFailed = "could not start session"
    static let unknownAgentReason = "unknown agent"
    static let codexMissingReason = "codex not found"

    /// Validates the request, stores the session, starts its agent and hands it the prompt
    /// (spec §6.1). Any failure after the session was stored rolls it back: the agent is
    /// stopped, its worktree discarded, and clients hear `sessionRemoved`.
    func startSession(_ request: NewSession) async -> [ServerMessage] {
        let (agent, mode) = (request.agent, request.mode)
        guard agent != .unknown else { return [.error(Self.unknownAgentReason)] }
        guard agent != .codex || config.codexPath != nil else { return [.error(Self.codexMissingReason)] }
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
        if let refusal = briefStartMismatch(request) { return [.error(refusal)] }
        if let refusal = await proposalRefusal(request.origin, projectPath: project.path, grant: request.grant) {
            return [.error(refusal)]
        }
        let id = newSessionId()
        let session = SessionInfo(
            id: id, name: SessionNaming.name(project: project.name, id: id), projectPath: project.path, status: .working,
            lastActivity: clock(), task: prompt.map { TextSanitizer.plain($0, maxLength: Self.maxTaskLength) },
            agent: agent, permissionMode: mode, title: title, drive: .structured
        )
        do {
            try store.upsert(session)
        } catch {
            log("host: starting a session failed: \(error)")
            await releaseProposalStart(request.origin)
            return [.error(Self.startFailed)]
        }
        // Set once an agent may have started: a proposal's claimed start is kept from then on.
        var agentStarting = false
        do {
            try await begin(session, request, prompt: prompt, choice: choice, projectName: project.name, agentStarting: &agentStarting)
            return [.sessionStarted(sessionId: id, projectPath: project.path)]
        } catch {
            if agentStarting {
                await abandonProposalStart(request.origin)
            } else {
                await releaseProposalStart(request.origin)
            }
            // Where its agent was to run (its worktree, once it has one), read before the rollback.
            let folder = launchFolder(of: id, else: project.path)
            await rollBack(session)
            log("host: starting session \(id) failed: \(Self.startFailureCode(error))")
            return [startFailure(error, folder: folder, resume: false)]
        }
    }

    /// The stored session's launch: its checkout, what a later launch repeats, the agent
    /// itself, and the prompt as its first message. The session exists before its agent
    /// can say anything.
    private func begin(
        _ session: SessionInfo, _ request: NewSession, prompt: String?, choice: LaunchChoice, projectName: String,
        agentStarting: inout Bool
    ) async throws {
        try store.setTitle(session.title, sessionId: session.id)
        try emit(.sessionUpdated(session))
        let cwd = try await checkout(for: session, isolation: request.isolation, title: session.title ?? prompt ?? projectName)
        // Recorded before the agent starts, so every launch runs where the first one did.
        try store.saveLaunch(LaunchRecord(
            sessionId: session.id, agent: session.agent, conversationId: nil, model: choice.model, effort: choice.effort,
            workingDirectory: cwd.path))
        // A grant revoked while its start was on its way: the agent is never launched.
        guard await grantStartMayLaunch(request) else { throw GrantStartEnded() }
        // A grant's prompt is the Supervisor's, marked before any agent starts; unmarked, it is not sent.
        let promptId = UUID()
        if request.grant != nil, prompt != nil, !(await markGrantAuthored(promptId, sessionId: session.id)) { throw GrantStartEnded() }
        agentStarting = true
        let driver = try await ensureRunning(session)
        // Again once the agent runs, before it is told anything: a grant revoked meanwhile gets
        // no prompt sent; the start is abandoned and its agent stopped.
        guard await grantStartMayLaunch(request) else { throw GrantStartEnded() }
        if let prompt {
            _ = try await driver.send(AgentInput(clientId: promptId, text: prompt, mentions: [], queueForNextTurn: false))
            // The agent took a message: its conversation exists from here on.
            keepConversation(of: session.id)
        } else if registry.session(session.id) != nil {
            // Nothing was asked: the agent waits for its first message. An agent that its
            // own first event already stopped has set the status itself.
            _ = setStatus(of: session.id, to: .idle)
        }
        log("host: started session \(session.id) (\(session.agent.rawValue), \(session.permissionMode.rawValue)) in \(projectName)")
        await announceLifecycle(of: session)
        await recordReviewStart(of: session)
        await recordProposalStart(request.origin, sessionId: session.id, projectPath: session.projectPath)
    }

    /// Undoes a session that could not be started: never an agent left running, never a
    /// row or a worktree left behind.
    func rollBack(_ session: SessionInfo) async {
        // An agent not proven stopped may still run: the session and its checkout stay, unreachable.
        guard await stopAgent(of: session.id) else { return await leaveUnreachable(session.id, notice: notStoppedNotice(of: session.id)) }
        await git.discardWorktree(of: session.id)
        forgetDrive(of: session.id)
        forgetLifecycle(of: session.id)
        try? store.removeSession(id: session.id)
        await timeline?.remove(sessionId: session.id)
        try? emit(.sessionRemoved(id: session.id))
    }

    /// Where session `id`'s agent was to run, as its launch record says; `fallback` when
    /// there is none (the start failed before it was recorded) or it cannot be read.
    func launchFolder(of id: String, else fallback: String) -> String {
        guard let record = try? store.launchRecord(sessionId: id) else { return fallback }
        return record.workingDirectory
    }

    /// A start failure as a word for the log: an agent failure's code, else the error's type.
    static func startFailureCode(_ error: any Error) -> String {
        (error as? AgentFailure).map(\.logWord) ?? String(describing: type(of: error))
    }

    func retire(_ sessionId: String) async -> [ServerMessage] {
        // A hand-off of the session is under way: it owns the agent and the window until it
        // is over, which takes seconds. Ending the session waits its turn.
        guard handoffs.flights[sessionId] == nil else { return [Self.handoffError(.busy)] }
        return await withSession(sessionId) { session in
            // From here on nothing starts an agent for it, whatever arrives meanwhile.
            self.drive.ending.insert(session.id)
            defer { self.drive.ending.remove(session.id) }
            // An agent not proven stopped may still run: the session and its checkout stay.
            guard await self.stopAgent(of: session.id, ending: true) else {
                await self.leaveUnreachable(session.id, notice: self.notStoppedNotice(of: session.id))
                throw AgentFailure.refused(Self.notStoppedCode)
            }
            if session.drive == .terminal {
                // A conversation open in a terminal: its window goes with the session.
                do {
                    try await self.tmux.kill(name: session.name)
                } catch {
                    self.log("host: tmux kill failed (session may already be gone): \(error)")
                }
            }
            self.expireDecisions(of: session, reason: Self.expiredReason)
            try await self.remove(session)
            await self.git.sessionEnded(session.id)
        }
    }

    func remove(_ session: SessionInfo) async throws(StoreFailure) {
        forgetDrive(of: session.id)
        forgetLifecycle(of: session.id)
        do {
            try store.removeSession(id: session.id)
            // Before clients hear of the removal: no timeline push follows it.
            await timeline?.remove(sessionId: session.id)
            reviewStarts.remove(session.id)
            reviewOpenings.remove(session.id)
            await removeAttachments(of: session.id)
            log("host: session \(session.id) removed")
            try emit(.sessionRemoved(id: session.id))
        } catch {
            throw StoreFailure()
        }
    }

    struct StoreFailure: Error {}

    /// Runs `body` for a known session. An agent's failure is answered with its own fixed
    /// words; any other error of a terminal window as "tmux failed".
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
        } catch let failure as AgentFailure {
            log("host: the agent of session \(id) failed: \(failure.logWord)")
            return [.error(failure.message)]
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

/// A grant's start whose grant ended before its agent was launched or told its prompt: rolled
/// back; an agent already launched is stopped having received nothing.
struct GrantStartEnded: Error {}
