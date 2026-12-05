import Foundation
import MCProtocol

/// The global thread: the supervisor panel every area shows, tied to no project. Each user
/// message may carry what the user is looking at (`SupervisorContext`), re-checked here.
/// Same budget, model (Sonnet, as `.chat`), per-run cap and refusals as a project thread;
/// one global run at a time. A message whose checked context has area `.doctor` (the panel's
/// "Doctor" switch) runs as a `.doctor` run instead, with that kind's limits, prompt and tools.
/// Subscribers are kept under `ThreadMessage.globalThread`.
extension SupervisorService {
    static let globalKey = ThreadMessage.globalThread
    /// Resolved decisions looked up (besides the pending ones) to re-check a context's decision.
    static let contextDecisionLookup = 200
    /// Follow-up doctor runs one diagnosis may start after diagnostics the user ran (spec §15.1,
    /// §15.3), so one diagnosis is at most 1 + 3 doctor runs.
    static let maxDoctorContinuations = 3

    func handleGlobal(_ message: ClientMessage, client: ClientOutbox?) async -> [ServerMessage] {
        switch message {
        case .openSupervisor:
            guard let client else { return [.error("no client channel")] }
            subscribers[Self.globalKey, default: [:]][client.id] = client
            resumeDraft(Self.globalKey, for: client.id)
            do {
                let thread = try globalState()
                return [.supervisorThread(thread), .supervisorBudget(await budget())]
                    + proposalReplies(for: thread, in: Self.globalKey) + globalNotesReply()
            } catch {
                return [.error(HostErrorText.storeFailure)]
            }
        case .sendSupervisorMessage(let text, let context):
            return await sendGlobal(text, context: context, client: client)
        default:
            subscribers[Self.globalKey]?[client?.id ?? UUID()] = nil
            return []
        }
    }

    /// The global thread, bounded like a project's so it fits one protocol line. A hook test
    /// that ran carries that as its `started`.
    func globalState() throws -> [ThreadMessage] {
        var budget = Self.maxStateThreadBytes
        let starts = try ledger.starts(projectPath: Self.globalKey)
        let thread = try ledger.globalThread().map { SupervisorStore.decorate($0, with: starts) }.reversed().prefix { message in
            budget -= message.body.utf8.count + (message.contextLabel?.utf8.count ?? 0) + Self.actionBytes(message.action)
            return budget >= 0
        }
        return thread.reversed()
    }

    private func sendGlobal(_ text: String, context raw: SupervisorContext?, client: ClientOutbox?) async -> [ServerMessage] {
        userClaims &+= 1
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [.error("empty message")] }
        guard text.utf8.count <= Self.maxThreadMessageBytes else { return [.error("message too long")] }
        guard !SupervisorText.hasHiddenScalars(text) else { return [.error("invalid characters")] }
        let checked: SupervisorContextCheck.Checked
        let running: [SessionInfo]
        let decisions: [DecisionRecord]
        do {
            decisions = try sessions.pendingDecisions() + sessions.recentResolved(limit: Self.contextDecisionLookup)
            running = try sessions.sessions()
            checked = SupervisorContextCheck.validate(
                raw, projects: await projects() ?? [], sessions: running, decisions: decisions)
        } catch {
            return [.error(HostErrorText.storeFailure)]
        }
        guard !busy.contains(Self.globalKey) else { return [.error("the supervisor is still answering")] }
        // From here to the launch nothing suspends but the refusal check itself.
        if let refusal = await refusal(path: Self.globalKey, origin: .onDemand) { return [.error(refusal)] }
        let message = ThreadMessage(
            id: UUID(), projectPath: Self.globalKey, role: .user, body: text, at: clock(), ideaId: nil,
            contextLabel: checked.context?.label)
        let earlier: [ThreadMessage]
        do {
            try ledger.insertGlobal(message, context: checked.context, runId: nil)
            earlier = try ledger.globalThread().filter { $0.id != message.id }
        } catch {
            return [.error(HostErrorText.storeFailure)]
        }
        broadcast(.threadMessage(message), to: Self.globalKey)
        let turn = GlobalTurn(
            message: message, context: checked.context, project: checked.project, earlier: earlier,
            sessions: running, decisions: decisions, kind: checked.context?.area == .doctor ? .doctor : .chat)
        let replies = launchGlobal(turn, client: client)
        // A briefing gives way once the message runs.
        if replies.isEmpty { await yieldBriefing() }
        return replies
    }

    /// The user's message, what it was sent with, the thread before it, and the project the
    /// run may read.
    struct GlobalTurn: Sendable {
        let message: ThreadMessage
        let context: SupervisorContext?
        let project: ProjectInfo?
        let earlier: [ThreadMessage]
        /// Every session and the recent decisions, as the host knew them when the message came.
        let sessions: [SessionInfo]
        let decisions: [DecisionRecord]
        /// `.doctor` for a message sent from the panel's Doctor mode, else `.chat`.
        let kind: SupervisorRunKind

        var projectSessions: [SessionInfo] {
            sessions.filter { $0.projectPath == project?.path }
        }
    }

    /// Starts the turn's run in the background. Synchronous: called right after `refusal`
    /// admitted it, with no suspension in between.
    func launchGlobal(_ turn: GlobalTurn, client: ClientOutbox?) -> [ServerMessage] {
        let run = SupervisorStore.Run(
            id: UUID(), projectPath: Self.globalKey, kind: turn.kind, origin: .onDemand, startedAt: clock())
        do {
            try ledger.begin(run)
        } catch {
            return [.error(HostErrorText.storeFailure)]
        }
        busy.insert(Self.globalKey)
        userRuns.insert(Self.globalKey)
        holdThread(Self.globalKey, run: run.id, key: turn.kind == .doctor ? .doctor : .global)
        runs[run.id] = Task { await self.executeGlobal(run, turn: turn, client: client) }
        return []
    }

    private func executeGlobal(_ run: SupervisorStore.Run, turn: GlobalTurn, client: ClientOutbox?) async {
        let failure = await performGlobal(run, turn: turn)
        let stopped = releaseThread(Self.globalKey, run: run.id, answered: failure == nil)
        if let reported = Self.reportable(failure, stopped: stopped, to: client) {
            // The answer to the client's `sendSupervisorMessage`, which ends its wait.
            let subject = HostErrorSubject(request: RequestName.sendSupervisorMessage)
            client?.send(.failure(HostError(.failed, message: "supervisor: \(reported)", subject: subject)))
        }
        do {
            try ledger.finish(
                run.id, status: failure == nil ? "ok" : "error", error: failure.map { stopped ? Self.stoppedByUser : $0 }, at: clock())
        } catch {
            log("supervisor: cannot finish run \(run.id): \(error)")
        }
        busy.remove(Self.globalKey)
        userRuns.remove(Self.globalKey)
        await broadcastBudget()
        runs[run.id] = nil
        cancelUnwatchedReviewCounts()
    }

    /// Nil on success, else why the run produced nothing.
    private func performGlobal(_ run: SupervisorStore.Run, turn: GlobalTurn) async -> String? {
        let fence = UntrustedFence()
        let readable = turn.project.flatMap { ProjectFiles(root: URL(fileURLWithPath: $0.path)) }
        let files = turn.kind == .doctor ? readable?.hidingAgentConfig : readable
        let listed = await listedProjects()
        // Every thread gets the global notes; one about a project gets that project's too.
        let notes: String?
        do {
            notes = try await memoryPart(thread: turn.project?.path, fence: fence)
        } catch {
            return HostErrorText.storeFailure
        }
        // A chat takes the panel's pending events; a doctor run leaves them for the next chat.
        let events = turn.kind == .chat ? takeEvents(.global) : []
        let asked = SupervisorPrompts.withEvents(
            await userPrompt(turn, readable: files != nil, projects: listed, fence: fence), events, fence: fence)
        let prompt = Self.withMemory(asked, notes)
        // The panel shows only the cards made for it (`worksInPanel`): nothing else may be proposed from it.
        let parts = SupervisorTools.registry.promptParts(
            in: ToolContext(kind: turn.kind, files: files, allowsProposals: false, allowsPanelProposals: true))
        let system = turn.kind == .doctor
            ? SupervisorPrompts.doctorSystem(fence: fence, tools: parts.tools, guidance: parts.guidance)
            : SupervisorPrompts.globalSystem(fence: fence, canRead: files != nil, tools: parts.tools, guidance: guidance(parts.guidance))
        let task = withHostReads(
            SupervisorTask(
                kind: turn.kind, system: system, user: prompt, files: files, fence: fence, projectPath: turn.project?.path ?? "",
                allowsProposals: false, allowsPanelProposals: true, projects: listed, sessions: turn.sessions,
                decisions: turn.decisions, app: app),
            projects: listed)
        var brainTurn = BrainTurn(task, thread: turn.kind == .doctor ? .doctor : .global, origin: run.origin, gate: spendGate(run))
        brainTurn.streams = true  // The user waits in the panel: the reply shows as it is written.
        let replyId = UUID()
        // A run stopped before its turn began spends nothing.
        guard let events = begin(brainTurn, run: run.id, in: Self.globalKey, replyId: replyId) else { return Self.stoppedByUser }
        switch await fold(events, run: run.id, in: Self.globalKey) {
        case .failure(let failure):
            return await note(failure)
        case .success(let answer):
            backoff = 0
            return storeGlobal(answer, id: replyId, of: run)
        }
    }

    /// Stores and pushes a panel run's reply under the id its draft was streamed with. Nil on
    /// success, else why it was not stored.
    private func storeGlobal(_ answer: SupervisorAnswer, id: UUID, of run: SupervisorStore.Run) -> String? {
        let reply = ThreadMessage(
            id: id, projectPath: Self.globalKey, role: .supervisor,
            body: SupervisorText.clean(answer.text, maxBytes: Self.maxThreadMessageBytes), at: clock(), ideaId: nil,
            action: answer.action)
        do {
            try ledger.insertGlobal(reply, context: nil, runId: run.id)
        } catch {
            return HostErrorText.storeFailure
        }
        broadcast(.threadMessage(reply), to: Self.globalKey)
        recordProposal(of: reply, thread: Self.globalKey)
        return nil
    }

    /// A doctor run is told the project's name only (`SupervisorPrompts.doctor`), and a run
    /// that continues after a hook test (its message is the host's) reads the result as
    /// such; a chat gets the panel's prompt with the project's git, sessions and summary.
    private func userPrompt(_ turn: GlobalTurn, readable: Bool, projects: [ProjectInfo], fence: UntrustedFence) async -> String {
        if turn.kind == .doctor, turn.message.role == .supervisor {
            return SupervisorPrompts.doctorContinuation(
                turn.message, thread: turn.earlier, projects: projects, project: readable ? turn.project : nil, fence: fence)
        }
        if turn.kind == .doctor {
            return SupervisorPrompts.doctor(
                turn.message, thread: turn.earlier, projects: projects, project: readable ? turn.project : nil, fence: fence)
        }
        return SupervisorPrompts.global(
            turn.message, context: turn.context, thread: turn.earlier, projects: projects,
            project: await projectPart(turn, readable: readable), fence: fence)
    }

    /// The attached project's git, sessions and summary, when it can be read. (A summary that
    /// cannot be read is left out.)
    private func projectPart(_ turn: GlobalTurn, readable: Bool) async
        -> (info: ProjectInfo, context: ProjectContext, summary: ProjectSummary?)?
    {
        guard let project = turn.project, readable else { return nil }
        let context = await gatherer.gather(
            repo: URL(fileURLWithPath: project.path), sessions: turn.projectSessions, timeline: await timeline(project.path))
        return (project, context, (try? ledger.latestSummary(projectPath: project.path)) ?? nil)
    }
}

extension SupervisorAnswer {
    /// A chat run's text (a chat run never answers with ideas: those read as empty).
    var text: String {
        if case .text(let value, _) = self { return value }
        return ""
    }

    /// What a chat run's reply proposes, if anything.
    var action: ThreadAction? {
        if case .text(_, let action) = self { return action }
        return nil
    }
}
