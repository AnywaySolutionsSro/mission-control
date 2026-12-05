import Foundation
import MCProtocol

/// Session briefs acted on by id (spec §6.1, §6.2). Acting answers with one `newSessionDraft`
/// per chosen brief, each carrying the brief and a `StartOrigin` that names the proposal and
/// the brief's position; nothing starts until the user starts it from the sheet, through the
/// ordinary `startSession`. That start is checked again (`briefStartRefusal`), and once the
/// session runs its step is linked to it (`recordBriefStart`). A brief starts one session at
/// most; the proposal is done once each of its briefs has.
extension SupervisorService {
    /// The briefs a proposal's action carries, in order; nil for any other action.
    static func briefs(of action: ThreadAction) -> [SessionBrief]? {
        switch action {
        case .startBrief(let brief): [brief]
        case .startBriefs(let briefs): briefs
        default: nil
        }
    }

    /// The drafts for the chosen rows (nil: every row) that have not started a session, after
    /// checking each brief again. One that no longer holds turns the proposal stale; one whose
    /// agent's catalog the host does not hold now is only refused.
    func draftBriefs(_ briefs: [SessionBrief], selection: [Int]?, _ asked: ProposalStore.Record) async -> [ServerMessage] {
        let chosen = selection ?? Array(briefs.indices)
        guard !chosen.isEmpty, chosen.count <= briefs.count, Set(chosen).count == chosen.count,
              chosen.allSatisfy(briefs.indices.contains)
        else {
            return [.error(Self.badSelection)]
        }
        guard await project(asked.thread) != nil else { return [.error(HostErrorText.unknownProject)] }
        let catalogs = await agentCatalogs()
        // Read again after the waits: another act may have settled it meanwhile.
        let record: ProposalStore.Record
        switch openRecord(asked.proposal.id) {
        case .failure(let refusal): return [.error(refusal.reason)]
        case .success(let found): record = found
        }
        do {
            let started = try proposals.starts(record.proposal.id)
            let rows = chosen.filter { !started.contains($0) }
            guard !rows.isEmpty else { return [.error(Self.briefsStarted)] }
            let facts = SessionBriefCheck.ProjectFacts(path: record.thread, board: try boardStore.board())
            for row in rows {
                guard let refusal = SessionBriefCheck.recheck(briefs[row], project: facts, catalogs: catalogs) else { continue }
                guard refusal.reason != SessionBriefCheck.catalogUnknown else { return [.error(refusal.reason)] }
                settle(record, to: .stale)
                return [.error(Self.proposalStale + " (" + refusal.reason + ")")]
            }
            return rows.map { row in
                .newSessionDraft(
                    projectPath: record.thread, prompt: briefs[row].prompt, brief: briefs[row],
                    origin: StartOrigin(proposal: record.proposal.id, brief: row))
            }
        } catch {
            log("supervisor: cannot check a brief again: \(error)")
            return [.error(HostErrorText.storeFailure)]
        }
    }

    static let briefChanged = "this start differs from the brief it names; start it from its card"

    /// Brief `index` of proposal record `id` as the host stored it, or its `revision` the user
    /// made (`reviseBrief`); nil for an unknown record, one that carries no briefs, an index it
    /// does not have, or a revision not stored. Read without the actor, for
    /// the presence check (`HostEngine.presenceStatement`), which signs this content.
    public nonisolated func storedBrief(_ id: UUID, index: Int, revision: Int? = nil) throws -> SessionBrief? {
        let store = ProposalStore(store: sessions)
        guard let record = try store.record(id), let briefs = Self.briefs(of: record.proposal.action),
              briefs.indices.contains(index) else { return nil }
        guard let revision else { return briefs[index] }
        return try store.revision(id, brief: index, revision)
    }

    /// Whether a start carries exactly what `brief` says: its prompt, mode and isolation, and
    /// the agent, model and effort it names (an agent it leaves to the project's default may be
    /// any). A card starts a brief as it is; anything else is not that brief's start.
    public static func startMatches(
        _ brief: SessionBrief, prompt: String?, mode: PermissionMode, isolation: SessionIsolation, agent: AgentKind,
        model: String?, effort: String?
    ) -> Bool {
        prompt == brief.prompt && mode == brief.mode && isolation == brief.isolation && (brief.agent ?? agent) == agent
            && model == brief.model && effort == brief.effort
    }

    /// The last known catalog of each agent the host knows of (`SupervisorAppAccess.catalog`).
    func agentCatalogs() async -> [AgentKind: SessionBriefCheck.AgentCatalogFacts] {
        var catalogs: [AgentKind: SessionBriefCheck.AgentCatalogFacts] = [:]
        for agent in [AgentKind.claude, .codex] {
            if let catalog = await app.catalog(agent) { catalogs[agent] = SessionBriefCheck.AgentCatalogFacts(catalog) }
        }
        return catalogs
    }

    /// Why a start of the proposal's brief at `index` in `projectPath` is refused, or nil: the
    /// proposal is unknown, not open, of another project, its step is no longer free, or the
    /// brief's start is claimed already. When nil, the start is claimed (`ProposalStore.claim`):
    /// a second start of the same brief, even one arriving at the same moment, is refused until
    /// the claim is released. A store that cannot be read refuses. With `grant`, the start is the
    /// grant's: it claims nothing and passes only while that grant holds the claim
    /// (`grantClaims`, made by `claimGranted`); anything else is "already started".
    func claimBriefStart(_ id: UUID, brief index: Int, projectPath: String, grant: UUID? = nil) -> String? {
        do {
            guard let record = try proposals.record(id), let briefs = Self.briefs(of: record.proposal.action),
                  briefs.indices.contains(index)
            else { return Self.unknownProposal }
            if let refusal = Self.refusal(of: record.proposal.state) { return refusal }
            guard record.thread == projectPath else { return Self.otherProject }
            if let grant {
                guard grantClaims[id] == grant, index == 0 else { return Self.alreadyStarted }
                // Revoked, expired or switched off since its claim: it never starts.
                guard grantMayAct(grant) else { return Self.grantEnded }
            }
            // Said first, so a second start hears why; the claim below is what holds.
            if grant == nil, try proposals.starts(id).contains(index) { return Self.alreadyStarted }
            if let step = briefs[index].stepId {
                let facts = SessionBriefCheck.ProjectFacts(path: projectPath, board: try boardStore.board())
                let free = Result { () throws(ToolRefusal) in try SessionBriefCheck.freeStep(step, in: facts) }
                if let refusal = free.failureReason { return refusal }
            }
            if grant != nil {
                // The grant's claim is used once.
                grantClaims[id] = nil
                return nil
            }
            return try proposals.claim(id, brief: index, at: clock()) ? nil : Self.alreadyStarted
        } catch {
            log("supervisor: reading a brief's proposal failed: \(error)")
            return HostErrorText.storeFailure
        }
    }

    /// The start's launch failed after its agent may have started: the claim stays (the brief
    /// counts as started), and the record turns stale, so the user asks again for a new brief.
    func abandonBriefStart(_ id: UUID) {
        do {
            guard let record = try proposals.record(id) else { return }
            log("supervisor: a brief's session failed after its agent may have started; its proposal is now stale")
            settle(record, to: .stale)
        } catch {
            log("supervisor: cannot read a failed brief's proposal: \(error)")
        }
    }

    /// Gives back the claim of a start that began no session (logged when it cannot be).
    func releaseBriefStart(_ id: UUID, brief index: Int) {
        do {
            try proposals.release(id, brief: index)
        } catch {
            log("supervisor: releasing a brief's start failed: \(error)")
        }
    }

    /// Records that the proposal's claimed brief at `index` started `sessionId` in
    /// `projectPath`, links its step to the session (only a free step of a goal of that
    /// project), and marks the proposal done once every brief has started. Anything that does
    /// not match, or was not claimed, is ignored.
    func recordBriefStart(_ id: UUID, brief index: Int, sessionId: String, projectPath: String) async {
        do {
            guard let record = try proposals.record(id), record.thread == projectPath,
                  let briefs = Self.briefs(of: record.proposal.action), briefs.indices.contains(index),
                  try proposals.recordStart(id, brief: index, sessionId: sessionId)
            else { return }
            if try proposals.started(id).count == briefs.count { settle(record, to: .done) }
            if let grant = grantActs[id], interruptOnStart.contains(grant) {
                log("supervisor: a session started as its grant was revoked with its sessions; interrupting it")
                _ = await grantRequests.interrupt(sessionId)
            }
            if let step = briefs[index].stepId { try await link(step, to: sessionId, projectPath: projectPath) }
        } catch {
            log("supervisor: recording a brief's start failed: \(error)")
        }
    }

    /// Links a free step of a goal of `projectPath` to the session, and pushes the goal.
    private func link(_ step: UUID, to sessionId: String, projectPath: String) async throws {
        let facts = SessionBriefCheck.ProjectFacts(path: projectPath, board: try boardStore.board())
        let free = Result { () throws(ToolRefusal) in try SessionBriefCheck.freeStep(step, in: facts) }
        guard let plan = facts.plan(of: step), free.failureReason == nil else { return }
        try boardStore.link(step: step, sessionId: sessionId)
        await goalChanged(plan.goal.id)
    }
}

extension Result where Failure == ToolRefusal {
    /// The refusal's reason; nil on success.
    var failureReason: String? {
        guard case .failure(let refusal) = self else { return nil }
        return refusal.reason
    }
}
