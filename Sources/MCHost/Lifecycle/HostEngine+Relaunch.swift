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

/// Restart, model and effort changes, and resuming a saved conversation (spec §6, §8).
///
/// - A restart stops the session's agent and starts it again on its own conversation: an
///   installed update applies, and nothing of the conversation is lost.
/// - A model or effort change reaches a live agent at once (`AgentSession.apply`), also while
///   it works; the stored choice is what every later launch of the session repeats.
extension HostEngine {
    static let busyReason = "session is busy"

    // MARK: Restart

    func restartSession(_ sessionId: String, _ lifecycle: AgentLifecycle) async -> [ServerMessage] {
        await withSettledSession(sessionId) { session in
            try await self.restart(session)
        }
    }

    /// Stops the session's agent and starts it again on its conversation (`ensureRunning`).
    /// A stop that is not proven fails the restart: the agent may run on as it was.
    func restart(_ session: SessionInfo) async throws {
        guard await stopAgent(of: session.id) else { throw AgentFailure.refused(Self.notStoppedCode) }
        _ = try await ensureRunning(session)
        log("host: session \(session.id) restarted")
    }

    // MARK: Model and effort

    func setSessionModel(
        _ sessionId: String, model: String?, effort: String?, _ lifecycle: AgentLifecycle
    ) async -> [ServerMessage] {
        guard model != nil || effort != nil else { return [.error("nothing to change")] }
        let found: SessionInfo?
        do {
            found = try session(sessionId)
        } catch {
            return [.error(HostErrorText.storeFailure)]
        }
        guard let session = found else { return [.error(HostErrorText.unknownSession)] }
        if let reason = Self.driveRefusal(for: session) { return [.error(reason)] }
        guard case .success(let choice) = await sessionCatalog(of: session).validate(model: model, effort: effort) else {
            return [.error("unknown model or effort")]
        }
        let driver = liveDriver(session.id)
        // Each part is stored once the agent took it: a model taken and an effort refused
        // leave the stored launch as the agent now runs. Only these two fields are written,
        // after the waits: whatever else of the launch was stored meanwhile (the
        // conversation of a first message) stays.
        var (taken, failure): ((model: String?, effort: String?), AgentFailure?) = ((nil, nil), nil)
        do throws(AgentFailure) {
            if let model = choice.model {
                try await driver?.apply(.model(model))
                taken.model = model
            }
            if let effort = choice.effort {
                try await driver?.apply(.effort(effort))
                taken.effort = effort
            }
        } catch {
            log("host: changing the model of session \(session.id) failed (\(error.logWord))")
            failure = error
        }
        do {
            try store.saveLaunchChoice(model: taken.model, effort: taken.effort, sessionId: session.id)
        } catch {
            log("host: storing the model of session \(session.id) failed: \(error)")
        }
        await announceLifecycle(of: session)
        return failure.map { [.error($0.message)] } ?? []
    }

    /// The models a session may switch to: what its agent listed in its catalog when it has
    /// one, else the agent's own list (`catalog(for:)`).
    func sessionCatalog(of session: SessionInfo) async -> ModelCatalog {
        if let models = compose.catalogs[session.id]?.models, let listed = ModelCatalog.listed(models, agent: session.agent) {
            return listed
        }
        return await catalog(for: session.agent)
    }

    // MARK: Resume

    func resumeConversation(_ request: ResumeRequest, _ lifecycle: AgentLifecycle) async -> [ServerMessage] {
        guard request.agent == .claude || request.agent == .codex else { return [.error("unknown agent")] }
        guard let conversation = ConversationIndex.conversationId(request.conversationId) else {
            return [.error("invalid conversation")]
        }
        guard let project = scanProjects().first(where: { $0.path == request.projectPath }) else {
            return [.error(HostErrorText.unknownProject)]
        }
        // Only a conversation of this project, as listed: never an arbitrary id.
        guard lifecycle.conversations.contains(agent: request.agent, projectPath: project.path, id: conversation) else {
            return [.error("unknown conversation")]
        }
        // One session per conversation: neither a stored session, nor a live agent, nor a
        // terminal session from before the update holds it.
        do throws(AgentFailure) {
            try lingeringHold(agent: request.agent, conversation: conversation, folder: project.path)
        } catch {
            return [.error(error.message)]
        }
        guard conversationIsFree(conversation, for: ""), ((try? session(conversation)) ?? nil) == nil else {
            return [.error("conversation already open")]
        }
        let choice: LaunchChoice
        switch await launchChoice(for: request.agent, model: request.model, effort: request.effort) {
        case .success(let checked): choice = checked
        case .failure(let failure): return [.error(failure.message)]
        }
        // A Claude session keeps its conversation's id as ours, as a new one does.
        let id = request.agent == .claude ? conversation : newSessionId()
        let session = SessionInfo(
            id: id, name: SessionNaming.name(project: project.name, id: id), projectPath: project.path, status: .idle,
            lastActivity: clock(), task: nil, agent: request.agent, permissionMode: request.mode, drive: .structured)
        let replies = await launchResumed(session, conversation: conversation, choice: choice)
        return replies.isEmpty ? [.sessionStarted(sessionId: id, projectPath: project.path)] : replies
    }

    static let resumeFailed = "could not resume the conversation"

    /// Stores the session bound to its conversation and starts its agent on it
    /// (`ensureRunning`, which resumes a stored conversation and checks again that nobody
    /// else holds it). Any failure rolls the session back, as a failed start does.
    func launchResumed(_ session: SessionInfo, conversation: String, choice: LaunchChoice) async -> [ServerMessage] {
        do {
            try store.upsert(session)
        } catch {
            log("host: resuming a conversation failed: \(error)")
            return [.error(Self.resumeFailed)]
        }
        do {
            try emit(.sessionUpdated(session))
            try store.saveLaunch(LaunchRecord(
                sessionId: session.id, agent: session.agent, conversationId: conversation, model: choice.model,
                effort: choice.effort, workingDirectory: session.projectPath))
            _ = try await ensureRunning(session)
            await announceLifecycle(of: session)
            await recordReviewStart(of: session)
            return []
        } catch {
            await rollBack(session)
            log("host: resuming a conversation failed: \(Self.startFailureCode(error))")
            return [startFailure(error, folder: session.projectPath, resume: true)]
        }
    }

    // MARK: Helpers

    /// The `PATH` every session gets, new, resumed or restarted: the login shell's, without
    /// what must not be on it (`SessionPath.cleaned`).
    func cleanedSessionPath() async -> String? {
        await sessionPath().map { SessionPath.cleaned($0) }
    }

    /// Runs `body` for a known session that is between turns, marked busy meanwhile. A
    /// session open in a terminal is refused.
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
        if let reason = Self.driveRefusal(for: session) { return [.error(reason)] }
        guard isSettled(session) else { return [.error(Self.busyReason)] }
        await setBusy(true, session)
        let replies: [ServerMessage]
        do {
            try await body(session)
            replies = []
        } catch let failure as AgentFailure {
            log("host: changing session \(session.id) failed (\(failure.logWord))")
            replies = [.error(failure.message)]
        } catch {
            log("host: changing session \(session.id) failed: \(error)")
            replies = [.error(HostErrorText.storeFailure)]
        }
        await setBusy(false, session)
        return replies
    }
}
