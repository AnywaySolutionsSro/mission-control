import Foundation
import MCProtocol

/// The event pump: what each `AgentEvent` of a session's driver changes (spec §3, §6).
///
/// Events of one session are handled one after the other, in the driver's order. Items and
/// streamed text go to the session's timeline; everything else goes through
/// `SessionReducer` into the stored `SessionInfo`. Every text of the agent's is untrusted:
/// nothing here logs it, and what is shown passes `LiveTimeline` or `TextSanitizer`.
///
/// The catalog, MCP servers and input states go to `HostEngine+Catalog` and
/// `HostEngine+Compose`, the limits to `HostEngine+Usage`. Not served here yet: approvals
/// beyond the fail-safe in `approvalArrived`.
extension HostEngine {
    static let turnEndedReason = "cancelled: the turn ended"
    static let withdrawnReason = "cancelled: the agent withdrew the request"
    static let approvalsUnavailable = "Octopod cannot show this request yet, so it was declined."
    static let interruptedNotice = "The turn was interrupted."
    static let conversationTakenNotice = "This conversation is already open in another session, so the agent was stopped."
    /// How long streamed text may wait before it is stored (`LiveTimeline.flushInterval`).
    static let flushDelay: Duration = .milliseconds(50)

    /// One event of the driver of `sessionId`. An event of a session that is gone is dropped.
    ///
    /// What the event changes about the session is read, decided and stored without a
    /// suspension in between, so nothing a client does meanwhile is overwritten by an older
    /// copy. What follows from it (pushes, notices, the lifecycle state) comes after.
    func handle(_ event: AgentEvent, from sessionId: String) async {
        await handle(event, from: sessionId, generation: registry.generation(of: sessionId))
    }

    /// `generation` is the launch the event's driver came from (`SessionRegistry`): its
    /// `exited` removes that driver and no other.
    func handle(_ event: AgentEvent, from sessionId: String, generation: Int?) async {
        switch event {
        case .item, .textDelta:
            // Nothing of the session's row changes: a streamed delta never reads the store.
            guard drive.driven.contains(sessionId) else { return }
            return await feedTimeline(event, of: sessionId)
        case .exited:
            // Asked before the row is read: the answer may take a suspension, and nothing
            // read before it may be stored after it.
            guard await !lostContact(sessionId) else { return }
        default:
            break
        }
        let found: SessionInfo?
        do {
            found = try session(sessionId)
        } catch {
            log("host: an event of session \(sessionId) was dropped, the store failed: \(error)")
            return
        }
        // With what the engine keeps beside the row, so the reducer sees what changes.
        guard let session = found?.with(backgroundTasks: backgroundTasks[sessionId]) else { return }
        switch event {
        case .ready(let ready):
            guard bindConversation(ready.conversationId, to: sessionId) else { return await conversationRefused(session) }
            drive.agentModes[sessionId] = ready.mode
            readied(ready, session)
        case .turnStarted:
            keepConversation(of: sessionId)
        case .approvalCancelled(let id):
            // Before the reducer: with nothing pending any more the session works again.
            if let decision = pending.cancel(id, sessionId: sessionId) {
                expireDecision(decision, reason: Self.withdrawnReason)
            }
        case .limits(let reported):
            limitsArrived(reported, agent: session.agent)
        case .catalog(let catalog):
            catalogArrived(catalog, of: session)
        case .mcp(let servers):
            mcpArrived(servers, of: session)
        case .inputState(let clientId, let state):
            inputStateArrived(clientId, state, of: sessionId)
        case .notice(let notice):
            noticed(notice, session)
        default:
            break
        }
        let delta = SessionReducer.reduce(
            event, session: session, hasPendingDecision: hasPendingDecision(sessionId), knownConversationId: nil)
        let updated = commit(delta, to: session)
        if delta.needsLogin == true { await signInRequired(of: session.agent) }
        switch event {
        case .ready: await signedIn(updated)
        case .approval(let request): await approvalArrived(request, session: updated)
        case .turnEnded(let end): await turnEnded(end, updated)
        case .exited(let exit): await agentExited(exit, was: session, now: updated, generation: generation)
        default: break
        }
    }

    // MARK: The timeline

    /// Items are stored at once. Streamed text is stored when `LiveTimeline` returns it: the
    /// first delta of an item at once, later ones when the flush that is then scheduled runs.
    private func feedTimeline(_ event: AgentEvent, of sessionId: String) async {
        let isDelta = if case .textDelta = event { true } else { false }
        // Changed in place: a copy per delta would copy the text streamed so far each time.
        let items = drive.timelines[sessionId, default: LiveTimeline()].apply(event, at: clock())
        if isDelta, items.isEmpty { scheduleFlush(of: sessionId) }
        await store(items, of: sessionId)
    }

    private func store(_ items: [TimelineItem], of sessionId: String) async {
        guard let timeline, !items.isEmpty else { return }
        await timeline.ingest(sessionId: sessionId, items: items, reset: false)
    }

    private func scheduleFlush(of sessionId: String) {
        guard drive.flushes[sessionId] == nil else { return }
        drive.flushes[sessionId] = Task {
            try? await Task.sleep(for: Self.flushDelay)
            await self.flushTimeline(of: sessionId)
        }
    }

    /// Stores the text that grew since it was last stored. The caller waited the interval
    /// (or the turn ended), so everything grown is due whatever the engine's clock says.
    func flushTimeline(of sessionId: String) async {
        drive.flushes.removeValue(forKey: sessionId)?.cancel()
        let due = clock().addingTimeInterval(LiveTimeline.flushInterval)
        guard let grown = drive.timelines[sessionId]?.flush(at: due) else { return }
        await store(grown, of: sessionId)
    }

    /// Ends what the timeline still shows as running, with one notice that says why.
    func closeTimeline(of sessionId: String, reason: String) async {
        drive.flushes.removeValue(forKey: sessionId)?.cancel()
        let closed = drive.timelines[sessionId, default: LiveTimeline()].closeOpenItems(reason: reason, at: clock())
        await store(closed, of: sessionId)
    }

    // MARK: The session

    /// Stores and announces what the event changed, and returns the session as it is now.
    /// A turn that finished takes the session's pending decisions with it.
    private func commit(_ delta: SessionDelta, to session: SessionInfo) -> SessionInfo {
        if let tasks = delta.background { backgroundTasks[session.id] = tasks }
        let updated = session.applying(delta, at: clock())
        if updated != session || delta.background != nil {
            do {
                try store.upsert(updated)
                if updated.status != session.status {
                    log("host: session \(session.id) \(session.status.rawValue) → \(updated.status.rawValue)")
                }
                try emit(.sessionUpdated(updated))
            } catch {
                log("host: updating session \(session.id) failed: \(error)")
            }
        }
        if delta.finishedTurn { expireDecisions(of: session, reason: Self.turnEndedReason) }
        return updated
    }

    private func hasPendingDecision(_ sessionId: String) -> Bool {
        do {
            return try store.pendingDecisions().contains { $0.sessionId == sessionId }
        } catch {
            log("host: reading the pending decisions of session \(sessionId) failed: \(error)")
            return false
        }
    }

    /// The handshake is done and its conversation is bound: the session runs unrestricted
    /// until its agent says otherwise, and the CLI version it reported is kept.
    private func readied(_ ready: AgentReady, _ session: SessionInfo) {
        if drive.restrictions.removeValue(forKey: session.id) != nil { announce(session) }
        guard let version = ready.cliVersion.flatMap(AgentVersion.parse) else { return }
        do {
            try store.setLaunchedVersion(version.description, sessionId: session.id)
        } catch {
            log("host: storing the agent version of session \(session.id) failed: \(error)")
        }
    }

    /// The agent reports a conversation the session may not hold (`bindConversation`): it is
    /// stopped, and the session says why.
    private func conversationRefused(_ session: SessionInfo) async {
        log("host: the agent of session \(session.id) reported a conversation it may not hold; stopped")
        dropAgent(of: session.id)
        _ = setStatus(of: session.id, to: .errored)
        await closeTimeline(of: session.id, reason: Self.conversationTakenNotice)
    }

    /// A turn ended by its result. Its last streamed text is stored; a turn that did not
    /// complete closes what still runs with a notice. The phone hears of a finished turn
    /// unless work goes on in the background (the agent then continues by itself), and of a
    /// failed one by its kind. The failure's own text is the agent's and is not shown here.
    private func turnEnded(_ end: TurnEnd, _ session: SessionInfo) async {
        switch end.outcome {
        case .completed:
            await flushTimeline(of: session.id)
            await signedIn(session)
            if !hasBackgroundWork(session.id) { notify(.finished, session: session) }
        case .interrupted:
            await closeTimeline(of: session.id, reason: Self.interruptedNotice)
        case .failed(let kind, _):
            await closeTimeline(of: session.id, reason: Self.failureNotice(kind))
            notify(Self.attention(for: kind), session: session)
        }
    }

    static func failureNotice(_ kind: TurnEnd.FailureKind) -> String {
        switch kind {
        case .auth: "The turn failed: the agent is not signed in."
        case .usageLimit: "The turn failed: the subscription's usage limit was reached."
        case .context: "The turn failed: the conversation no longer fits the model's context."
        case .other: "The turn failed."
        }
    }

    static func attention(for kind: TurnEnd.FailureKind) -> AttentionKind {
        switch kind {
        case .auth: .loginRequired
        case .usageLimit: .limitReached
        case .context, .other: .errored
        }
    }

    /// Quiet notices: none becomes conversation text, and none is logged with its text (a
    /// warning may quote the agent). Codex's "folder not trusted" restricts the session.
    private func noticed(_ notice: AgentNotice, _ session: SessionInfo) {
        guard notice == .warning(CodexSession.untrustedFolderWarning) else { return }
        drive.restrictions[session.id] = .untrustedFolder
        log("host: session \(session.id) runs read-only, Codex does not trust its folder")
        announce(session)
    }

    /// Tells clients what changed about the session beside its stored fields (`flagged`).
    func announce(_ session: SessionInfo) {
        do {
            try emit(.sessionUpdated(session))
        } catch {
            log("host: announcing session \(session.id) failed: \(error)")
        }
    }

    // MARK: Background work

    /// The session's background work as its agent last reported it.
    func hasBackgroundWork(_ sessionId: String) -> Bool {
        backgroundTasks[sessionId] != nil
    }

    // MARK: Sign-in

    /// The agent's sign-in ended: every session of that agent says so until one of them
    /// completes a handshake or a turn again.
    private func signInRequired(of agent: AgentKind) async {
        flagSignIn(of: agent)
        await announceLifecycle(of: storedSessions(of: agent).map(\.id))
    }

    /// A handshake or a turn succeeded: the agent is signed in, whatever was flagged.
    private func signedIn(_ session: SessionInfo) async {
        guard lifecycleRuntime.needsLogin.contains(session.id) else { return await announceLifecycle(of: session) }
        clearSignIn(of: session.agent)
        await announceLifecycle(of: storedSessions(of: session.agent).map(\.id))
    }

    // MARK: Approvals

    /// Fail safe until approvals are wired through the approval broker: the request is
    /// declined, never allowed and never left for a rule to answer. An answer that cannot be
    /// sent leaves the agent waiting, which the turn's end or an interrupt resolves.
    func approvalArrived(_ request: ApprovalRequest, session: SessionInfo) async {
        guard let driver = registry.session(session.id) else { return }
        do throws(AgentFailure) {
            try await driver.answer(request.id, with: .deny(message: Self.approvalsUnavailable))
            log("host: declined a request of session \(session.id): approvals are not served yet")
        } catch {
            log("host: a request of session \(session.id) could not be declined (\(ClaudeSession.code(of: error)))")
        }
    }

    /// Expires what the session still has pending: its agent no longer waits for any of it,
    /// so a late answer finds nothing to answer.
    func expireDecisions(of session: SessionInfo, reason: String) {
        _ = pending.cancelAll(sessionId: session.id)
        do {
            try expirePending(of: session, reason: reason)
        } catch {
            log("host: expiring the decisions of session \(session.id) failed: \(error)")
        }
    }

    private func expireDecision(_ id: UUID, reason: String) {
        do {
            try store.expire(id: id, at: clock(), reason: reason)
            if let record = try store.decision(id: id) { try emit(.decisionResolved(record)) }
        } catch {
            log("host: expiring a withdrawn decision failed: \(error)")
        }
    }
}

extension SessionInfo {
    /// The session after `delta`: its status (and then its last activity) and metrics. Every
    /// other field is kept, the permission mode too: it is the user's choice, and what the
    /// agent reports it runs with is kept apart (`DriveState.agentModes`).
    func applying(_ delta: SessionDelta, at now: Date) -> SessionInfo {
        SessionInfo(
            id: id, name: name, projectPath: projectPath, status: delta.status ?? status,
            lastActivity: delta.status == nil ? lastActivity : now, task: task, agent: agent,
            permissionMode: permissionMode, needsTerminal: needsTerminal,
            model: delta.metrics?.model ?? model,
            contextUsedPercent: delta.metrics?.contextUsedPercent ?? contextUsedPercent,
            costUSD: delta.metrics?.costUSD ?? costUSD, trustPrompt: trustPrompt, backgroundTasks: backgroundTasks,
            title: title, drive: drive, restriction: restriction)
    }
}
