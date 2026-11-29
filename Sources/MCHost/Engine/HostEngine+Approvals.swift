import Foundation
import MCCore
import MCProtocol

/// What a client or the phone asks for a pending decision.
struct DecisionWish: Sendable {
    var verdict: Verdict
    /// The user's note. Never a form's values or a question's answers.
    var message: String?
    var scope: DecisionScope?
    /// A form's values, by field key. Passed to the agent; never stored or logged.
    var form: [String: JSONValue]?
    var switchMode: PermissionMode?
    /// A question's answers (`answerQuestion`); nil for `decide`.
    var answers: [QuestionAnswer]?
    var decider = DecidedBy.user
}

/// Approvals over the agents' own protocols (spec §5, §7.1): a request a live agent sent is
/// answered at once (by a rule) or becomes a pending decision, and the decision the user or
/// the phone makes becomes the one answer that request gets.
///
/// What holds here:
/// - An allow is written only for a rule's allow or an explicit decision on a pending
///   record, and only after that record is stored. No error path writes one.
/// - A decision answers the request `PendingApprovals` holds for it (`take`), in the session
///   that asked, once. A decision that holds none answers nothing.
/// - An allow is for exactly what was shown: the live request is read again
///   (`ApprovalBroker.shown`) and must still match the record's tool, detail and notes.
/// - A form's values and a secret answer go to the agent and nowhere else: not into the
///   record, its reason, an event or the log.
/// - Nothing but a client's `decide` / `answerQuestion` and the phone's verified reply
///   reaches `decide`. The supervisor has no path to it.
extension HostEngine {
    static let unknownDecision = "unknown decision"
    static let answerInAppError = "a question is answered, not approved: update Octopod"
    static let notAQuestionError = "not a pending question"
    static let invalidAnswerError = "that answer does not fit the question"
    static let denyOnlyError = "this request can only be denied"
    static let formValuesError = "the form's values are missing"
    static let doesNotFitError = "that approval does not fit the request"
    static let notDeliveredError = "the answer did not reach the agent"
    static let turnInterruptedReason = "cancelled: the turn was interrupted"
    static let replacedReason = "cancelled: the agent asked again"
    /// The "rule" a request is denied by when it no longer reads as the user was shown it.
    static let changedRule = "changed-since-shown"
    static let changedReason = "The request changed after it was shown, so it was denied."
    /// The "rule" a request is denied by when it reuses the id of one the user is deciding.
    static let reusedRule = "request-id-reused"
    static let reusedReason = "The agent asked again under the same id, so it was denied."
    static let unsupportedFormReason = "Octopod cannot show this form, so it was declined."
    static let notHeldDenial = "Octopod could not show this request, so it was denied."
    /// The "rule" a request is denied by when the session already has as many pending as it may.
    static let notHeldRule = "request-not-held"
    static let unrecordedDenial = "Octopod could not record this request, so it was denied."
    static let ruleAnswerLostNotice = "A rule answered a request, but the answer did not reach the agent. Interrupt the turn if it does not go on."
    static let modeSwitchFailedNotice = "The plan was approved, but the agent did not switch its mode."
    static let phoneChangedNotice = " · not approved from the phone: the request changed, so it was denied"
    /// The prefix of the id of a notice the approval path writes into a conversation.
    static let noticePrefix = "octopod-approval-"
    /// What a secret answer is stored and shown as.
    static let secretPlaceholder = "(hidden)"
    /// A driver's refusals that mean the request is closed: it has its answer, the agent
    /// withdrew it, or an earlier answer may have landed. Nothing waits on it.
    /// So does `request changed`: the id is open for another request, which has its own card.
    static let closedRequestCodes: Set<String> = [
        ClaudeSession.alreadyAnswered, ClaudeSession.unknownRequest, ClaudeSession.answerPending,
        ClaudeSession.requestChanged, CodexSession.unknownRequest, CodexSession.requestChanged,
    ]

    // MARK: Arrival

    /// A request of the live agent of `session`: the rules answer it at once, or it becomes
    /// a pending decision. An event of an agent the engine let go of is dropped.
    ///
    /// `asking`: the request is asked whatever the rules say. A request the user already
    /// decided, whose answer did not reach the agent, is never a rule's to answer.
    /// `quiet`: the request was found in a restored journal; it is asked without a push.
    func approvalArrived(_ request: ApprovalRequest, session: SessionInfo, asking: Bool = false, quiet: Bool = false) async {
        guard let driver = registry.session(session.id) else { return }
        let disposition = ApprovalBroker.dispose(
            request, session: session, checkout: checkoutRoot(of: session), rules: rules, mustAsk: asking)
        switch disposition {
        case .answer(let answer, let rule):
            await answerAtOnce(request, with: answer, rule: rule, session: session, driver: driver)
        case .ask(let draft):
            // The process that asks: a restore matches its decisions only to that process.
            let agent = await registry.transport(session.id)?.identity()
            await ask(request, draft, session: session, driver: driver, agent: agent, quiet: quiet)
        }
    }

    /// An answer nobody is asked for: a rule's allow, or a form that cannot be shown
    /// (declined). It is recorded first and shows in "Decided for you". When the record
    /// cannot be stored the request is denied, never allowed. An answer that cannot be
    /// written leaves a notice in the conversation: the agent may still wait.
    ///
    /// A request id the user is deciding is never a rule's to allow: the card shown under
    /// it is withdrawn, and what the agent asks under it now is denied.
    private func answerAtOnce(
        _ request: ApprovalRequest, with given: ApprovalAnswer, rule: String, session: SessionInfo, driver: any AgentSession
    ) async {
        var (answer, decider, reason) = (given, DecidedBy.rule(rule), Self.unsupportedFormReason)
        if pending.holds(request.id, sessionId: session.id), let shown = pending.cancel(request.id, sessionId: session.id) {
            expireDecision(shown, reason: Self.replacedReason)
            (answer, decider, reason) = (Self.refusal(of: request, message: Self.reusedReason), .rule(Self.reusedRule), Self.reusedReason)
        }
        // Only an allow is recorded as one; any other answer is a denial.
        let allowed = if case .allow = answer { true } else { false }
        let record = Self.record(
            of: request, in: session, status: allowed ? .allowed : .denied, by: decider, reason: allowed ? nil : reason,
            at: clock())
        do {
            try store.insert(record)
        } catch {
            log("host: a request of session \(session.id) could not be recorded, so it is denied: \(error)")
            return await deny(request, of: session.id, driver: driver, saying: Self.unrecordedDenial)
        }
        announceResolution(record)
        do throws(AgentFailure) {
            try await driver.answer(request.id, digest: request.digest, with: answer)
        } catch {
            log("host: an answer for session \(session.id) was not delivered (\(error.logWord))")
            await note(Self.ruleAnswerLostNotice, in: session.id)
        }
    }

    /// The record of a request that was answered without asking.
    private static func record(
        of request: ApprovalRequest, in session: SessionInfo, status: DecisionStatus, by decider: DecidedBy,
        reason: String?, at now: Date
    ) -> DecisionRecord {
        let shown = ApprovalBroker.shown(request)
        let project = URL(fileURLWithPath: session.projectPath).lastPathComponent
        let headline = if case .tool(_, let input) = request.kind {
            Headline.make(toolName: shown.toolName, input: input, project: project)
        } else {
            TextSanitizer.plain(project + " · " + shown.toolName, maxLength: Headline.maxLength)
        }
        let id = UUID()
        return DecisionRecord(
            id: id, sessionId: session.id, requestId: id.uuidString, toolName: shown.toolName, headline: headline,
            detail: shown.detail, status: status, decidedBy: decider, reason: reason, createdAt: now, decidedAt: now,
            detailTruncated: shown.detailTruncated, notes: shown.notes)
    }

    /// The request becomes a pending decision. It is held first, so only a request that
    /// `PendingApprovals` holds is ever shown as decidable. One it does not take (too many
    /// pending, an id out of bounds) is denied, with a record under `notHeldRule`.
    ///
    /// A request that cannot be stored or announced is forgotten and denied: nobody may
    /// decide what clients never saw, and the agent is not left waiting in silence.
    private func ask(
        _ request: ApprovalRequest, _ draft: DecisionDraft, session: SessionInfo, driver: any AgentSession,
        agent: ProcessIdentity?, quiet: Bool
    ) async {
        let id = UUID()
        switch pending.add(request, decision: id, sessionId: session.id) {
        case .kept:
            break
        case .replaced(let displaced):
            // The agent asks something else under the id: what was shown under it is withdrawn.
            expireDecision(displaced, reason: Self.replacedReason)
        case .alreadyHeld, .full, .invalid:
            return await declineUnheld(request, session: session, driver: driver)
        }
        // The record's request id is its own id: the agents' ids repeat across sessions.
        let record = DecisionRecord(
            id: id, sessionId: session.id, requestId: id.uuidString, toolName: draft.toolName, headline: draft.headline,
            detail: draft.detail, status: .pending, decidedBy: nil, reason: nil, createdAt: clock(), decidedAt: nil,
            ruleReason: draft.ruleReason, detailTruncated: draft.detailTruncated || draft.denyOnly,
            question: draft.question, plan: draft.plan, form: draft.form, offersSessionScope: draft.offersSessionScope,
            notes: draft.notes)
        do {
            try store.insert(record)
        } catch {
            _ = pending.take(decision: id)
            log("host: a request of session \(session.id) could not be stored, so it is denied: \(error)")
            return await deny(request, of: session.id, driver: driver, saying: Self.unrecordedDenial)
        }
        do {
            // The agent's request id: a host that restores the session finds the record by it.
            try store.saveRequestLink(
                DecisionRequestLink(decisionId: id, agentRequestId: request.id.raw, digest: request.digest, agent: agent),
                sessionId: session.id)
        } catch {
            _ = pending.take(decision: id)
            expireDecision(id, reason: Self.unannouncedReason)
            log("host: a request of session \(session.id) could not be linked, so it is denied: \(error)")
            return await deny(request, of: session.id, driver: driver, saying: Self.unrecordedDenial)
        }
        do {
            try emit(.decisionCreated(record))
            try transition(session, to: .waitingOnMe)
        } catch {
            _ = pending.take(decision: id)
            expireDecision(id, reason: Self.unannouncedReason)
            log("host: a request of session \(session.id) could not be announced, so it is denied: \(error)")
            return await deny(request, of: session.id, driver: driver, saying: Self.unrecordedDenial)
        }
        if !quiet { notifyPhone(of: record, project: URL(fileURLWithPath: session.projectPath).lastPathComponent) }
    }

    /// A request that is not held is denied, and recorded as denied under `notHeldRule`.
    private func declineUnheld(_ request: ApprovalRequest, session: SessionInfo, driver: any AgentSession) async {
        log("host: denied a request of session \(session.id) that could not be held")
        let record = Self.record(
            of: request, in: session, status: .denied, by: .rule(Self.notHeldRule), reason: Self.notHeldDenial, at: clock())
        do {
            try store.insert(record)
            announceResolution(record)
        } catch {
            log("host: the denial of a request of session \(session.id) could not be recorded: \(error)")
        }
        await deny(request, of: session.id, driver: driver, saying: nil, message: Self.notHeldDenial)
    }

    /// Writes the "no" to a request nobody is asked about, and leaves `notice` in the
    /// conversation. Never an allow. A "no" that cannot be written is logged: the turn's
    /// end or an interrupt then ends the request.
    private func deny(
        _ request: ApprovalRequest, of sessionId: String, driver: any AgentSession, saying notice: String?,
        message: String = HostEngine.unrecordedDenial
    ) async {
        do throws(AgentFailure) {
            try await driver.answer(request.id, digest: request.digest, with: Self.refusal(of: request, message: message))
        } catch {
            log("host: a request of session \(sessionId) could not be denied (\(error.logWord))")
        }
        if let notice { await note(notice, in: sessionId) }
    }

    /// One notice in the session's conversation, in Octopod's own words.
    func note(_ text: String, in sessionId: String) async {
        let item = TimelineItem(id: Self.noticePrefix + UUID().uuidString.lowercased(), at: clock(), kind: .notice(text: text))
        await handle(.item(item), from: sessionId)
    }

    /// The "no" of each kind of request.
    static func refusal(of request: ApprovalRequest, message: String?) -> ApprovalAnswer {
        switch request.kind {
        case .tool, .plan: .deny(message: message)
        case .question: .skipQuestion
        case .elicitation: .form(accepted: false, values: [:])
        }
    }
}

/// Approvals of a restored session (spec §6a.2): the requests its replay showed meet their
/// stored decisions, found by the agent's request id (`DecisionRequestLink`), never by
/// `DecisionRecord.requestId`, which is the decision's own.
extension HostEngine {
    static let closedOnRestoreReason = "cancelled: the agent no longer waits on it"
    static let redeliveryLostNotice = "A decision you made did not reach the agent. Interrupt the turn if it does not go on."
    /// The most replayed requests kept for one session until its restore is settled.
    static let maxReplayedRequests = Store.maxRequestLinks

    /// A request a restored session's replay showed. Kept until the restore is settled; one
    /// sent again under its id replaces the one before.
    func replayedRequest(_ request: ApprovalRequest, of sessionId: String) {
        var requests = drive.replayed[sessionId] ?? []
        requests.removeAll { $0.id == request.id }
        guard requests.count < Self.maxReplayedRequests else {
            return log("host: a replayed request of session \(sessionId) was not kept: too many")
        }
        requests.append(request)
        drive.replayed[sessionId] = requests
    }

    /// The replay of a restored session ended. Each request it showed that the agent still
    /// waits on (`DurableSession.openRequests`, and not among `answeredRequests`):
    /// - with a pending stored decision, is held again under that same record: the card
    ///   the user had, with no new decision and no push;
    /// - with a resolved stored decision whose answer never reached the agent, gets that
    ///   answer now, once (`redelivery`);
    /// - with none, is asked as a new decision (the rules may answer it), without a push.
    /// Every pending decision the session had before that nothing holds now expires: its
    /// request is closed ("unknown request" and "already answered" alike).
    func settleRestore(of sessionId: String) async {
        defer { endGate(of: sessionId) }
        await mergeHistory(of: sessionId)
        let requests = drive.replayed.removeValue(forKey: sessionId) ?? []
        guard let driver = registry.session(sessionId), let durable = driver as? any DurableSession else { return }
        let before = ((try? store.pendingDecisions()) ?? []).filter { $0.sessionId == sessionId }.map(\.id)
        let open = Set(await durable.openRequests)
        let answered = Set(await durable.answeredRequests)
        let agent = await registry.transport(sessionId)?.identity()
        let links: [DecisionRequestLink]
        do {
            links = try store.requestLinks(sessionId: sessionId)
        } catch {
            log("host: reading the decisions of restored session \(sessionId) failed: \(error)")
            links = []
        }
        var held: Set<UUID> = []
        for request in requests where open.contains(request.id) && !answered.contains(request.id) {
            if let kept = await rebind(request, of: sessionId, links: links.filter { $0.matches(request, of: agent) }, driver: driver) {
                held.insert(kept)
            }
        }
        for id in before where !held.contains(id) { expireDecision(id, reason: Self.closedOnRestoreReason) }
        if !held.isEmpty, let session = try? session(sessionId) { try? transition(session, to: .waitingOnMe) }
        try? settle(sessionId: sessionId)
        // Requests that came while this ran are live ones: asked as usual, once the gate is open.
        let late = drive.replayed.removeValue(forKey: sessionId) ?? []
        endGate(of: sessionId)
        for request in late {
            guard let session = try? session(sessionId) else { break }
            await approvalArrived(request, session: session)
        }
    }

    /// One open request of a restored session and its stored decision, if it has one
    /// (`links` are the ones of this request of this same process, newest first). Returns
    /// the decision it is held under again; nil when it was answered, asked anew, or could
    /// not be held, and then it is denied: no request is left waiting without a card.
    private func rebind(
        _ request: ApprovalRequest, of sessionId: String, links: [DecisionRequestLink], driver: any AgentSession
    ) async -> UUID? {
        guard let session = try? session(sessionId) else { return nil }
        guard let record = links.first.flatMap({ try? store.decision(id: $0.decisionId) }) else {
            await approvalArrived(request, session: session, quiet: true)
            return nil
        }
        guard record.status == .pending else {
            await redeliver(record, to: request, of: sessionId, driver: driver)
            return nil
        }
        switch pending.add(request, decision: record.id, sessionId: sessionId) {
        case .kept: return record.id
        case .replaced(let displaced):
            expireDecision(displaced, reason: Self.replacedReason)
            return record.id
        case .alreadyHeld, .full, .invalid:
            log("host: a restored request of session \(sessionId) could not be held, so it is denied")
            await deny(request, of: sessionId, driver: driver, saying: nil, message: Self.notHeldDenial)
            return nil
        }
    }

    /// Writes the answer a stored decision was resolved with to the request that never got
    /// it. The agent applies a write once (its id is made from the request), so a host that
    /// dies again meanwhile does not double it. An answer that cannot be written leaves a
    /// notice in the conversation.
    private func redeliver(_ record: DecisionRecord, to request: ApprovalRequest, of sessionId: String, driver: any AgentSession) async {
        do throws(AgentFailure) {
            try await driver.answer(request.id, digest: request.digest, with: Self.redelivery(of: record, for: request))
            log("host: delivered a decision of session \(sessionId) that the last run did not")
        } catch {
            log("host: a decision of session \(sessionId) was not delivered after the restore (\(error.logWord))")
            await note(Self.redeliveryLostNotice, in: sessionId)
        }
    }

    /// What a resolved record answers its request with when it is given again: never more
    /// than `ApprovalBroker.answer` allows for it with no scope, form or mode switch, so at
    /// most a single allow. A question with a secret item (its typed answer was never
    /// stored), a form, an expired record and anything that no longer fits is a "no".
    static func redelivery(of record: DecisionRecord, for request: ApprovalRequest) -> ApprovalAnswer {
        let hasSecret = record.question?.items.contains(where: \.secret) == true
        guard !hasSecret, let answer = ApprovalBroker.answer(for: record, request: request, scope: nil, form: nil, switchMode: nil) else {
            return refusal(of: request, message: record.status == .denied ? record.reason : nil)
        }
        return answer
    }
}
