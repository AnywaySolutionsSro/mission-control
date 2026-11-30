import Foundation
import MCProtocol

/// What a run is for.
enum SupervisorWork: Sendable {
    case summary, ideas
    /// A reply to this (stored) user message.
    case chat(ThreadMessage)
    /// A turn the host started for these followed goals (`SupervisorService+Events`): a chat
    /// turn whose answer is a feed item.
    case wake([SupervisorService.WakeGoal])

    var kind: SupervisorRunKind {
        switch self {
        case .summary: .summary
        case .ideas: .ideas
        case .chat, .wake: .chat
        }
    }
}

extension SupervisorService {
    /// Why no run may start for `path` now, or nil. The busy check comes after the only
    /// suspension point, so a caller that launches without awaiting again cannot race another.
    /// With `yieldingWake`, a project busy only with its wake is not busy: the caller takes the
    /// wake's place (`takeWake`) before it suspends again.
    func refusal(path: String, origin: SupervisorRunOrigin, yieldingWake: Bool = false) async -> String? {
        let inputs = await budgetInputs()
        if let until = backoffUntil, clock() < until {
            return "the API is rate limited; try again after \(Int(until.timeIntervalSince(clock()).rounded(.up))) s"
        }
        if case .refuse(let reason) = BudgetPolicy.admit(inputs, origin: origin, reservationUSD: 0) { return reason }
        guard !busy.contains(path) || (yieldingWake && wakeRuns[path] != nil) else { return "the supervisor is busy with this project" }
        return nil
    }

    /// Starts a run in the background; the reply is an error or nothing.
    func start(_ work: SupervisorWork, path: String, origin: SupervisorRunOrigin, client: ClientOutbox?) async
        -> [ServerMessage]
    {
        guard let project = await project(path) else { return [.error(HostErrorText.unknownProject)] }
        if let refusal = await refusal(path: path, origin: origin) { return [.error(refusal)] }
        return launch(work, project: project, origin: origin, client: client)
    }

    /// Marks the project busy and runs `work` in the background. Synchronous: called right
    /// after `refusal` admitted it, with no suspension in between.
    func launch(_ work: SupervisorWork, project: ProjectInfo, origin: SupervisorRunOrigin, client: ClientOutbox?)
        -> [ServerMessage]
    {
        let path = project.path
        let run = SupervisorStore.Run(id: UUID(), projectPath: path, kind: work.kind, origin: origin, startedAt: clock())
        do {
            try ledger.begin(run)
        } catch {
            return [.error(HostErrorText.storeFailure)]
        }
        busy.insert(path)
        if case .wake = work { wakeRuns[path] = run.id }
        if origin == .onDemand { userRuns.insert(path) }
        // Only the reply to a typed message can be stopped: never a summary, ideas or a wake.
        if origin == .onDemand, case .chat = work { holdThread(path, run: run.id, key: .project(path)) }
        pushState(path)
        runs[run.id] = Task { await self.execute(run, work: work, project: project, client: client) }
        return []
    }

    /// Sends the project's state to its subscribers. False (logged) when the state cannot be read.
    @discardableResult
    func pushState(_ path: String) -> Bool {
        do {
            send(try state(of: path))
            return true
        } catch {
            log("supervisor: cannot read the state of a project: \(error)")
            return false
        }
    }

    private func execute(
        _ run: SupervisorStore.Run, work: SupervisorWork, project: ProjectInfo, client: ClientOutbox?
    ) async {
        let failure = await perform(run, work: work, project: project)
        let stopped = releaseThread(project.path, run: run.id, answered: failure == nil)
        if let reported = Self.reportable(failure, stopped: stopped, to: client) {
            let subject = HostErrorSubject(path: project.path)
            client?.send(.failure(HostError(.failed, message: "supervisor: \(reported)", subject: subject)))
        }
        do {
            try ledger.finish(
                run.id, status: failure == nil ? "ok" : "error", error: failure.map { stopped ? Self.stoppedByUser : $0 }, at: clock())
        } catch {
            log("supervisor: cannot finish run \(run.id): \(error)")
        }
        // A wake that gave way no longer holds the project: the typed message's run does.
        if yieldedWakes.remove(run.id) == nil { busy.remove(run.projectPath) }
        if wakeRuns[run.projectPath] == run.id { wakeRuns[run.projectPath] = nil }
        if run.origin == .onDemand { userRuns.remove(run.projectPath) }
        pushState(run.projectPath)
        await broadcastBudget()
        runs[run.id] = nil
        cancelUnwatchedReviewCounts()
    }

    /// Nil on success, else why the run produced nothing.
    private func perform(_ run: SupervisorStore.Run, work: SupervisorWork, project: ProjectInfo) async -> String? {
        let repo = URL(fileURLWithPath: project.path)
        guard let files = ProjectFiles(root: repo) else { return "the project cannot be read" }
        let running = (try? sessions.sessions()) ?? []
        let mine = running.filter { $0.projectPath == project.path }
        let context = await gatherer.gather(repo: repo, sessions: mine, timeline: await timeline(project.path))
        let fence = UntrustedFence()
        let prompt: String
        let ideas: [SupervisorIdea]
        do {
            // A chat may propose a session for one of these (`propose_session`).
            ideas = run.kind == .chat ? try ledger.openIdeas(projectPath: project.path) : []
            let asked = try self.prompt(work, project: project, context: context, fence: fence, ideas: ideas)
            prompt = Self.withMemory(asked, try await memoryPart(thread: project.path, fence: fence))
        } catch {
            return HostErrorText.storeFailure
        }
        // A wake knows its own project only (Z3 I1): no other project can be named or read.
        let isWake = run.origin == .event
        let listed = isWake ? [project] : await listedProjects()
        // What is offered depends only on the kind, the project and where proposals may go.
        let parts = SupervisorTools.registry.promptParts(
            in: ToolContext(kind: run.kind, files: files, allowsProposals: true, isWake: run.origin == .event))
        let system = SupervisorPrompts.system(
            run.kind, fence: fence, tools: parts.tools, guidance: run.kind == .chat ? guidance(parts.guidance) : parts.guidance,
            wake: run.origin == .event)
        let task = withHostReads(
            SupervisorTask(
                kind: run.kind, origin: run.origin, system: system, user: prompt, files: files, fence: fence, projectPath: project.path,
                ideas: ideas, isProjectThread: true, projects: listed, sessions: isWake ? mine : running, decisions: decisions(of: mine),
                app: app),
            projects: listed)
        let gate = spendGate(run)
        var turn = BrainTurn(task, thread: .project(project.path), origin: run.origin, gate: gate)
        // Only a typed message's reply is shown as it is written.
        turn.streams = run.origin == .onDemand && run.kind == .chat
        // A wake that gave way, or a run stopped, before its turn began spends nothing.
        if yieldedWakes.contains(run.id) { return Self.wakeGaveWay }
        let replyId = UUID()
        guard let events = begin(turn, run: run.id, in: project.path, replyId: replyId) else { return Self.stoppedByUser }
        switch await fold(events, run: run.id, in: project.path) {
        case .failure(let failure):
            return await note(failure)
        case .success(let answer):
            backoff = 0
            do {
                let kept = try await wakeAnswer(answer, work: work, projectPath: run.projectPath)
                return try store(kept, of: run, work: work, headSha: context.headSha, replyId: replyId)
            } catch {
                return HostErrorText.storeFailure
            }
        }
    }

    private func prompt(
        _ work: SupervisorWork, project: ProjectInfo, context: ProjectContext, fence: UntrustedFence,
        ideas: [SupervisorIdea]
    ) throws -> String {
        let summary = try ledger.latestSummary(projectPath: project.path)
        switch work {
        case .summary:
            return SupervisorPrompts.summary(project: project, context, fence: fence)
        case .ideas:
            return SupervisorPrompts.ideas(
                project: project, context, summary: summary, existing: try ledger.allIdeas(projectPath: project.path),
                fence: fence)
        case .chat(let message):
            // The thread without the message being answered, which goes last on its own.
            let thread = try ledger.thread(projectPath: project.path).filter { $0.id != message.id }
            return SupervisorPrompts.chat(
                project: project, context, summary: summary, thread: thread,
                idea: try message.ideaId.flatMap { try ledger.idea(id: $0) }, latest: message.body, fence: fence,
                ideas: ideas, events: takeEvents(.project(project.path)))
        case .wake(let goals):
            return SupervisorPrompts.wake(
                project: project, context, summary: summary, thread: try ledger.thread(projectPath: project.path),
                events: takeEvents(.project(project.path), woken: Set(goals.map(\.id))), fence: fence)
        }
    }

    /// Persists and pushes the answer. Nil on success, else why it was not usable. (The
    /// agent answers an ideas run only with ideas and other runs only with text.)
    private func store(
        _ answer: SupervisorAnswer, of run: SupervisorStore.Run, work: SupervisorWork, headSha: String?, replyId: UUID
    ) throws -> String? {
        switch answer {
        case .ideas(let value):
            let drafts: [IdeaDraft]
            do {
                drafts = try IdeaSchema.validate(value, limit: run.origin == .scheduled ? ScheduledIdeasPolicy.maxIdeas : IdeaSchema.maxIdeas)
            } catch {
                return "the ideas were invalid (\(error.reason))"
            }
            var seen = Set(try ledger.allIdeas(projectPath: run.projectPath).map { IdeaSchema.dedupeKey($0.idea.title) })
            for draft in drafts where seen.insert(IdeaSchema.dedupeKey(draft.title)).inserted {
                let idea = SupervisorIdea(
                    id: UUID(), projectPath: run.projectPath, kind: draft.kind, title: draft.title,
                    rationale: draft.rationale, proposedPrompt: draft.proposedPrompt, businessLogic: draft.businessLogic,
                    status: .new, createdAt: clock())
                try ledger.insert(idea, runId: run.id)
                broadcast(.ideaUpdated(idea), to: run.projectPath)
            }
            recordHead(headSha, of: run)
            return nil
        case .text(let text, let action):
            if case .wake(let goals) = work {
                try storeWake(text, action: action, goals: goals, of: run)
            } else if case .chat(let message) = work {
                // The id the draft was streamed under, so the whole reply takes the draft's place.
                let reply = ThreadMessage(
                    id: replyId, projectPath: run.projectPath, role: .supervisor,
                    body: SupervisorText.clean(text, maxBytes: Self.maxThreadMessageBytes), at: clock(),
                    ideaId: message.ideaId, action: action)
                try ledger.insert(reply, runId: run.id)
                broadcast(.threadMessage(reply), to: run.projectPath)
                recordProposal(of: reply, thread: run.projectPath)
            } else {
                let summary = ProjectSummary(
                    projectPath: run.projectPath, generatedAt: clock(), headSha: headSha,
                    body: SupervisorText.clean(text, maxBytes: Self.maxSummaryBytes))
                try ledger.insert(summary, runId: run.id)
                broadcast(.projectSummary(summary), to: run.projectPath)
            }
            return nil
        }
    }

    /// A wake's answer: kept in the thread, with its card (if any) recorded, but pushed as no
    /// thread message (the run's end pushes the project's state to whoever has it open); the
    /// feed item is what the user sees.
    private func storeWake(_ text: String, action: ThreadAction?, goals: [WakeGoal], of run: SupervisorStore.Run) throws {
        // A wake that gave way to a typed message leaves nothing: no reply, no card, no item.
        guard !yieldedWakes.contains(run.id) else { return }
        let reply = ThreadMessage(
            id: UUID(), projectPath: run.projectPath, role: .supervisor,
            body: SupervisorText.clean(text, maxBytes: Self.maxThreadMessageBytes), at: clock(), ideaId: nil, action: action)
        try ledger.insert(reply, runId: run.id)
        recordProposal(of: reply, thread: run.projectPath)
        postWake(goals, answer: reply.body)
    }

    /// A wake's answer with its action checked again (`wakeAction`); any other answer as it is.
    func wakeAnswer(_ answer: SupervisorAnswer, work: SupervisorWork, projectPath: String) async throws -> SupervisorAnswer {
        guard case .wake(let goals) = work, case .text(let text, let action) = answer else { return answer }
        return .text(text, action: try await wakeAction(action, goals: goals, projectPath: projectPath))
    }

    /// What a wake's reply may carry (Z3 I1), checked again before it is stored, recorded and
    /// offered to the grants (`recordProposal` → `considerGrant`): only one brief for the next
    /// step (`StepStatus.next`, on the board as derived now) of a goal this wake was woken for,
    /// of this project, active and followed. Anything else is dropped (logged): the reply stays,
    /// with no card. The tool's own check (`DelegationTools.wakeRefusal`) is the first; this one
    /// does not trust it.
    func wakeAction(_ action: ThreadAction?, goals: [WakeGoal], projectPath: String) async throws -> ThreadAction? {
        guard let action else { return nil }
        let woken = Set(goals.filter { $0.projectPath == projectPath }.map(\.id))
        guard case .startBrief(let brief) = action, let step = brief.stepId,
              let plan = try await derivedBoard(where: { $0.projectPath == projectPath && woken.contains($0.id) })
                .first(where: { $0.steps.contains { $0.id == step } }),
              plan.goal.follows, plan.goal.status == .active, StepStatus.next(in: plan.steps)?.id == step
        else {
            log("supervisor: a wake proposed something a wake may not; its card was dropped")
            return nil
        }
        return action
    }

    /// The ledger's error of a wake that gave way to a typed message.
    static let wakeGaveWay = "the wake gave way to the user's message"

    /// Takes the place of the project's wake, if one runs: it is marked as given way (its
    /// answer will be dropped, its ledger row kept, and its end will not free the project),
    /// and the project stays busy for the caller. Synchronous; the caller then cancels its turn.
    func takeWake(_ path: String) -> Bool {
        guard let id = wakeRuns.removeValue(forKey: path) else { return false }
        yieldedWakes.insert(id)
        return true
    }

    /// Stops the project's wake, if one runs, and frees the project.
    func yieldWake(_ path: String) async {
        guard takeWake(path) else { return }
        busy.remove(path)
        await brain.cancel(thread: .project(path))
    }

    /// Records the HEAD an ideas run saw once it stored its ideas, so scheduled ideas wait for
    /// a new commit (`SupervisorService+Scheduled`). A failure is logged; the run still counts.
    private func recordHead(_ headSha: String?, of run: SupervisorStore.Run) {
        guard let headSha else { return }
        do {
            try ledger.recordIdeasHead(headSha, projectPath: run.projectPath, at: clock())
        } catch {
            log("supervisor: cannot record the HEAD an ideas run saw: \(error)")
        }
    }

    /// The recent decisions of these sessions only: a project run never reads another
    /// project's requests (the panel reads them all).
    func decisions(of sessions: [SessionInfo]) -> [DecisionRecord] {
        let ids = Set(sessions.map(\.id))
        return recentDecisions().filter { ids.contains($0.sessionId) }
    }

    /// The task with what the host's read tools need: read-only git over the gatherer's
    /// process runner, the listed projects by name, the supervisor's own records and the
    /// home folder the service was given.
    func withHostReads(_ task: SupervisorTask, projects: [ProjectInfo]) -> SupervisorTask {
        var task = task
        task.git = HardenedSupervisorGit(runner: gatherer.runner, tools: gatherer.tools)
        task.project = { name in ProjectLookup.match(name, in: projects) }
        task.reads = SupervisorSelfReads(
            ideas: { path in await self.recordedIdeas(projectPath: path) },
            summary: { path in await self.recordedSummary(projectPath: path) },
            budget: { await self.budget() },
            suggestions: { await self.suggestions(projectPath: $0) })
        task.reads.notes = { path in await self.memoryNotes(projectPath: path ?? SupervisorNotesStore.globalScope) }
        task.reads.board = { path in await self.boardGoals(projectPath: path) }
        task.reads.catalog = app.catalog
        task.home = home
        return task
    }

    /// A project's notes, or (`SupervisorNotesStore.globalScope`) the global ones, with their
    /// kinds and dates, for a run's tools; none (logged) when the store cannot be read.
    func memoryNotes(projectPath: String) -> [SupervisorNote] {
        do {
            return try SupervisorNotesStore(store: sessions).memory(projectPath: projectPath)
        } catch {
            log("supervisor: a tool cannot read the notes: \(error)")
            return []
        }
    }

    /// The notes part of a run's prompt (`MemoryPrompt.part`) for a thread about `projectPath`
    /// (nil: the global thread): the global notes, then the project's. Throws when the store
    /// cannot be read, so a run fails rather than going ahead without the user's notes.
    func memoryPart(thread projectPath: String?, fence: UntrustedFence) async throws -> String? {
        let notes = SupervisorNotesStore(store: sessions)
        let global = try notes.memory(projectPath: SupervisorNotesStore.globalScope)
        let own = try projectPath.map { try notes.memory(projectPath: $0) } ?? []
        return await MemoryPrompt.part(thread: projectPath, notes: { $0 == nil ? global : own }, now: clock(), fence: fence)
    }

    /// `prompt` with the notes part before it, when there is one.
    static func withMemory(_ prompt: String, _ part: String?) -> String {
        part.map { $0 + "\n\n" + prompt } ?? prompt
    }

    /// A project's ideas as the ledger has them; none (logged) when it cannot be read.
    func recordedIdeas(projectPath: String) -> [(idea: SupervisorIdea, dismissReason: String?)] {
        do {
            return try ledger.allIdeas(projectPath: projectPath)
        } catch {
            log("supervisor: a tool cannot read the ideas: \(error)")
            return []
        }
    }

    /// A project's latest summary; none (logged) when it cannot be read.
    func recordedSummary(projectPath: String) -> ProjectSummary? {
        do {
            return try ledger.latestSummary(projectPath: projectPath)
        } catch {
            log("supervisor: a tool cannot read the summary: \(error)")
            return nil
        }
    }

    // MARK: - Spending

    /// The run's gate: each request reserved in the ledger before it is sent, settled after.
    func spendGate(_ run: SupervisorStore.Run) -> SupervisorSpendGate {
        SupervisorSpendGate(
            reserve: { amount in await self.reserve(amount, for: run) },
            settle: { reserved, charged, usage in await self.settle(run.id, reserved: reserved, charged: charged, usage: usage) })
    }

    /// Nil when the request may start (its worst case is now held by the run), else why not.
    func reserve(_ amount: Double, for run: SupervisorStore.Run) async -> String? {
        // Switching scheduled ideas or briefings off stops such a run before its next request.
        if run.origin == .scheduled, run.kind == .ideas, !config.scheduledIdeas { return "scheduled ideas were switched off" }
        if run.kind == .briefing, !config.briefings.enabled { return "briefings were switched off" }
        if let until = backoffUntil, clock() < until { return "the API is rate limited" }
        let inputs = await budgetInputs()
        guard let period = currentPeriod() else { return BudgetPolicy.state(inputs).1 }
        do {
            let decision = try ledger.reserve(amount, for: run.id, in: period) { spent in
                var current = inputs
                current.spentUSD = spent
                return BudgetPolicy.admit(current, origin: run.origin, reservationUSD: amount)
            }
            guard case .refuse(let reason) = decision else { return nil }
            return reason
        } catch {
            log("supervisor: cannot reserve budget: \(error)")
            return HostErrorText.storeFailure
        }
    }

    func settle(_ runId: UUID, reserved: Double, charged: Double, usage: SupervisorUsage) async {
        do {
            try ledger.settle(runId, reserved: reserved, charged: charged, usage: usage)
        } catch {
            log("supervisor: cannot settle a request of run \(runId): \(error)")
        }
        await broadcastBudget()
    }

    /// Records what a brain's failure says about the key, the rate limit or billing; returns its text.
    func note(_ failure: BrainFailure) async -> String {
        switch failure {
        case .missingKey:
            return "no API key stored"
        case .budget(let reason):
            return reason
        case .runCap:
            return "the run reached its own spending cap"
        case .noAnswer(let reason):
            return reason
        case .api(let failure):
            return await note(failure)
        }
    }

    private func note(_ failure: AnthropicError) async -> String {
        switch failure {
        case .keyRejected:
            if let key = await keys.apiKey() { rejectedKey = Self.fingerprint(key) }
            return "API key rejected"
        case .rateLimited:
            backoff = min(max(backoff * 2, Self.minBackoff), Self.maxBackoff)
            backoffUntil = clock().addingTimeInterval(backoff)
            return "the API is rate limited; backing off \(Int(backoff)) s"
        case .billing(let message):
            billingStop = (message, currentPeriod()?.end ?? .distantFuture)
            return "the API refused for billing: \(message)"
        case .rejected(let status, let message):
            return "the API refused the request (\(status)): \(message)"
        case .transport:
            return "the API could not be reached"
        case .badResponse(let reason):
            return "the API answered unexpectedly: \(reason)"
        }
    }
}
