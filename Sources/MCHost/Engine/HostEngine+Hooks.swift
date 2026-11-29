import Foundation
import MCCore
import MCProtocol

/// Hook intake: permission requests through the rules to pending decisions, waiting
/// hooks and their grace period, notifications and the phone pushes they cause.
extension HostEngine {
    public func handleHook(_ envelope: HookEnvelope) async -> HookReply {
        let none = HookReply(verdict: nil, message: nil, requestId: envelope.requestId)
        logHook(envelope)
        noteHook(from: envelope.sessionId)
        noteRun(envelope)
        noteActivity(of: envelope.sessionId)
        bindConversation(of: envelope)
        switch envelope.kind {
        case .permissionRequest:
            return await permission(envelope) ?? none
        case .notification:
            notification(envelope)
        case .stop:
            await refreshBackground(of: envelope.sessionId)
            // With work still running in the background Claude continues by itself: not finished.
            if let session = setStatus(of: envelope.sessionId, to: .idle), !hasBackgroundWork(session.id) {
                notify(.finished, session: session)
            }
        case .stopFailure:
            if let session = setStatus(of: envelope.sessionId, to: .errored) {
                notify(AttentionPush.kind(forStopError: envelope.payload["error"]?.stringValue), session: session)
            }
            await noteStopFailure(envelope)
        case .sessionStart, .preToolUse:
            // Both agents report these two; each has its own handling.
            await sharedLifecycle(envelope)
        case .userPromptSubmit, .preCompact:
            markWorking(envelope.sessionId)
        case .postToolUse, .postToolUseFailure:
            toolFinished(envelope)
            await refreshBackground(of: envelope.sessionId)
        case .subagentStart, .subagentStop:
            // Not activity of the session itself: Claude runs a prompt-suggestion subagent after
            // every Stop, which would flip an idle session back to working (live test, B1/M1).
            break
        case .postCompact:
            // Compaction is over; the turn goes on and its next hook says what happens.
            break
        case .sessionEnd:
            await sessionEnded(envelope)
        case .statusLine:
            statusLine(envelope)
        }
        return none
    }

    /// `nil` means no decision.
    private func permission(_ envelope: HookEnvelope) async -> HookReply? {
        do {
            if let existing = try store.decision(requestId: envelope.requestId.uuidString) {
                // A request id only re-attaches or replays for the session and tool that made it.
                guard existing.sessionId == envelope.sessionId,
                      existing.toolName == envelope.payload["tool_name"]?.stringValue
                else { return nil }
                let input = envelope.payload["tool_input"]
                guard existing.status == .pending else { return Self.reply(for: existing, input: input) }
                waiters.note(input: existing.question == nil ? nil : input, for: existing.id)
                return await wait(for: existing.id, requestId: envelope.requestId)
            }
            guard let session = try session(envelope.sessionId),
                  let tool = envelope.payload["tool_name"]?.stringValue, !tool.isEmpty
            else { return nil }
            let input = envelope.payload["tool_input"] ?? .null
            // A question is the user's to answer: never the rules' (nor any mode's) to decide.
            if tool == QuestionLimits.toolName { return try await ask(envelope, input: input, in: session) }
            let root = URL(fileURLWithPath: session.projectPath)
            let headline = Headline.make(toolName: tool, input: input, project: root.lastPathComponent)
            let now = clock()
            // Claude's live shell cwd from the hook payload, never the project directory.
            let cwd = envelope.payload["cwd"]?.stringValue.flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : nil }
            // A command that asks to run outside the sandbox is never a rule's to allow.
            let outcome = Headline.disablesSandbox(toolName: tool, input: input)
                ? .escalate(reason: ApprovalBroker.sandboxReason)
                : rules.evaluate(toolName: tool, toolInput: input, projectRoot: checkoutRoot(of: session), cwd: cwd)
            let (allowedBy, ruleReason) = Self.bypassAllows(session) ? (Self.bypassRule, nil) : Self.classify(outcome)
            let detail = Headline.detail(toolName: tool, input: input)
            let record = DecisionRecord(
                id: UUID(), sessionId: session.id, requestId: envelope.requestId.uuidString, toolName: tool,
                headline: headline, detail: detail.text,
                status: allowedBy == nil ? .pending : .allowed, decidedBy: allowedBy.map { .rule($0) },
                reason: nil, createdAt: now, decidedAt: allowedBy == nil ? nil : now,
                ruleReason: ruleReason, detailTruncated: detail.truncated
            )
            try store.insert(record)
            guard allowedBy == nil else {
                // Rule decisions show in "Decided for you"; announcing is best effort.
                announceResolution(record)
                return Self.reply(for: record)
            }
            try announce(record, in: session)
            notePhoneScope(of: record.id, cwd: cwd, root: checkoutRoot(of: session))
            notifyPhone(of: record, tool: tool, project: root.lastPathComponent)
            return await wait(for: record.id, requestId: envelope.requestId)
        } catch {
            log("host: permission request failed, no decision: \(error)")
            return nil
        }
    }

    /// The "rule" a bypass session's request is allowed by (shown in "Decided for you").
    static let bypassRule = "bypass-mode"

    /// Codex in bypass runs with approvals off, yet still asks for each MCP tool its config
    /// does not pre-approve: the user chose not to be asked, so the host allows it. Claude's
    /// bypass keeps asking for its protected folders on purpose; those still reach the user.
    static func bypassAllows(_ session: SessionInfo) -> Bool {
        session.agent == .codex && session.permissionMode == .bypass
    }

    /// The allowing rule, or why the user must decide.
    private static func classify(_ outcome: RuleOutcome) -> (allowedBy: String?, ruleReason: String?) {
        switch outcome {
        case .allow(let rule): (rule, nil)
        case .escalate(let reason): (nil, reason)
        case .undecided: (nil, undecidedReason)
        }
    }

    func announce(_ record: DecisionRecord, in session: SessionInfo) throws {
        do {
            try emit(.decisionCreated(record))
            try transition(session, to: .waitingOnMe)
        } catch {
            // Nobody may decide what clients never saw; the hook falls back to the terminal.
            try? store.expire(id: record.id, at: clock(), reason: Self.unannouncedReason)
            throw error
        }
    }

    /// Suspends until the decision is resolved. Cancelling the task (the hook connection
    /// closed) detaches this waiter and, once no waiter is left, starts the grace period.
    func wait(for decision: UUID, requestId: UUID) async -> HookReply {
        let token = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                waiters.add(continuation, token: token, for: decision)
            }
        } onCancel: {
            Task { await self.detach(token: token, from: decision, requestId: requestId) }
        }
    }

    /// A waiter already resumed by a decision (cancelled just after it) is left alone.
    private func detach(token: UUID, from decision: UUID, requestId: UUID) {
        if let waiter = waiters.remove(token: token, for: decision) {
            waiter.resume(returning: HookReply(verdict: nil, message: nil, requestId: requestId))
            if waiters.count(for: decision) == 0 {
                startGrace(for: decision)
            }
        }
    }

    func startGrace(for decision: UUID) {
        let period = gracePeriod
        waiters.startGrace(for: decision) { generation in
            Task {
                try? await Task.sleep(for: period)
                self.graceElapsed(for: decision, generation: generation)
            }
        }
    }

    /// No hook re-attached in time: the user answered in the terminal or the session ended.
    private func graceElapsed(for decision: UUID, generation: Int) {
        do {
            guard waiters.takeGrace(for: decision, generation: generation),
                  let record = try store.pendingDecisions().first(where: { $0.id == decision })
            else { return }
            try store.expire(id: decision, at: clock(), reason: Self.expiredReason)
            hooksInProject.remove(decision)
            if let expired = try store.decision(requestId: record.requestId) {
                try emit(.decisionResolved(expired))
                try settle(sessionId: record.sessionId)
            }
        } catch {
            log("host: expiring a decision failed: \(error)")
        }
    }

    /// `input` is Claude's tool input, which an answered question's reply carries back.
    static func reply(for record: DecisionRecord, input: JSONValue? = nil) -> HookReply {
        let requestId = UUID(uuidString: record.requestId)
        switch record.status {
        case .allowed where record.question != nil: return answerReply(for: record, input: input)
        case .allowed: return HookReply(verdict: .allow, message: nil, requestId: requestId)
        case .denied: return HookReply(verdict: .deny, message: record.reason, requestId: requestId)
        case .pending, .expired: return HookReply(verdict: nil, message: nil, requestId: requestId)
        }
    }

    private func notification(_ envelope: HookEnvelope) {
        guard let type = envelope.payload["notification_type"]?.stringValue,
              Self.attentionTypes.contains(type),
              let session = setStatus(of: envelope.sessionId, to: .waitingOnMe)
        else { return }
        notify(.question, session: session)
    }

    /// A phone push that is not attention a session asks for (a new device connected): no
    /// kind switches it off and nothing coalesces it.
    func notifyAlways(headline: String) {
        guard let notifier else { return }
        Task { await notifier.notify(headline: headline) }
    }

    /// The phone push for `kind` in `session`: "<project> …".
    func notify(_ kind: AttentionKind, session: SessionInfo) {
        let project = URL(fileURLWithPath: session.projectPath).lastPathComponent
        notify(kind, sessionId: session.id, headline: AttentionPush.headline(kind, project: project))
    }

    func notify(_ kind: AttentionKind, sessionId: String, headline: String) {
        guard let notifier, pushGate.admit(kind, sessionId: sessionId, at: clock()) else { return }
        Task { await notifier.notify(kind, headline: headline) }
    }
}
