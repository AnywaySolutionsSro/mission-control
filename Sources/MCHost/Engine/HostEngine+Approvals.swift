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
    /// What a secret answer is stored and shown as.
    static let secretPlaceholder = "(hidden)"
    /// A driver's refusals that mean the request is closed: it has its answer, the agent
    /// withdrew it, or an earlier answer may have landed. Nothing waits on it.
    static let closedRequestCodes: Set<String> = [
        ClaudeSession.alreadyAnswered, ClaudeSession.unknownRequest, ClaudeSession.answerPending,
        CodexSession.unknownRequest,
    ]

    // MARK: Arrival

    /// A request of the live agent of `session`: the rules answer it at once, or it becomes
    /// a pending decision. An event of an agent the engine let go of is dropped.
    func approvalArrived(_ request: ApprovalRequest, session: SessionInfo) async {
        guard let driver = registry.session(session.id) else { return }
        switch ApprovalBroker.dispose(request, session: session, checkout: checkoutRoot(of: session), rules: rules) {
        case .answer(let answer, let rule):
            await answerAtOnce(request, with: answer, rule: rule, session: session, driver: driver)
        case .ask(let draft):
            ask(request, draft, session: session, driver: driver)
        }
    }

    /// An answer nobody is asked for: a rule's allow, Codex's bypass, or a form that cannot
    /// be shown (declined). It is recorded first and shows in "Decided for you"; an answer
    /// whose record cannot be stored is not sent.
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
            return log("host: a request of session \(session.id) could not be recorded, so it stays unanswered: \(error)")
        }
        announceResolution(record)
        do throws(AgentFailure) {
            try await driver.answer(request.id, with: answer)
        } catch {
            log("host: an answer for session \(session.id) was not delivered (\(ClaudeSession.code(of: error)))")
        }
    }

    /// The record of a request that was answered at once.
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
    /// `PendingApprovals` holds is ever shown as decidable; one it does not take (too many
    /// pending, an id out of bounds) is declined and never shown.
    ///
    /// A request that cannot be stored or announced is forgotten and stays unanswered:
    /// nobody may decide what clients never saw, and the turn's end or an interrupt ends it.
    private func ask(_ request: ApprovalRequest, _ draft: DecisionDraft, session: SessionInfo, driver: any AgentSession) {
        let id = UUID()
        switch pending.add(request, decision: id, sessionId: session.id) {
        case .kept:
            break
        case .replaced(let displaced):
            // The agent asks something else under the id: what was shown under it is withdrawn.
            expireDecision(displaced, reason: Self.replacedReason)
        case .alreadyHeld, .full, .invalid:
            return decline(request, of: session.id, driver: driver)
        }
        // A form whose message hid text shows less than its server said: deny only, no fields.
        let hidden = Self.hidesText(request)
        // The record's request id is its own id: the agents' ids repeat across sessions.
        let record = DecisionRecord(
            id: id, sessionId: session.id, requestId: id.uuidString, toolName: draft.toolName, headline: draft.headline,
            detail: draft.detail, status: .pending, decidedBy: nil, reason: nil, createdAt: clock(), decidedAt: nil,
            ruleReason: hidden ? ApprovalBroker.unreadableReason : draft.ruleReason,
            detailTruncated: draft.detailTruncated || draft.denyOnly || hidden,
            question: draft.question, plan: draft.plan, form: hidden ? nil : draft.form,
            offersSessionScope: draft.offersSessionScope, notes: draft.notes)
        do {
            try store.insert(record)
        } catch {
            _ = pending.take(decision: id)
            return log("host: a request of session \(session.id) could not be stored, so it stays unanswered: \(error)")
        }
        do {
            try emit(.decisionCreated(record))
            try transition(session, to: .waitingOnMe)
        } catch {
            _ = pending.take(decision: id)
            expireDecision(id, reason: Self.unannouncedReason)
            return log("host: a request of session \(session.id) could not be announced, so it stays unanswered: \(error)")
        }
        notifyPhone(of: record, project: URL(fileURLWithPath: session.projectPath).lastPathComponent)
    }

    /// An MCP server's message that holds a control character other than a line break or a
    /// tab. Cleaning drops a complete escape sequence together with the text it carries and
    /// does not count that as a cut, so the form would read as whole while showing less
    /// than the server sent. Every escape sequence starts with such a character.
    static func hidesText(_ request: ApprovalRequest) -> Bool {
        guard case .elicitation(_, let message, _, _) = request.kind else { return false }
        return message.unicodeScalars.contains { $0.properties.generalCategory == .control && !"\n\r\t".unicodeScalars.contains($0) }
    }

    /// Says no to a request that is not held, without waiting for the write. Never an allow.
    private func decline(_ request: ApprovalRequest, of sessionId: String, driver: any AgentSession) {
        log("host: declined a request of session \(sessionId) that could not be held")
        let answer = Self.refusal(of: request, message: Self.notHeldDenial)
        Task { try? await driver.answer(request.id, with: answer) }
    }

    /// The "no" of each kind of request.
    static func refusal(of request: ApprovalRequest, message: String?) -> ApprovalAnswer {
        switch request.kind {
        case .tool, .plan: .deny(message: message)
        case .question: .skipQuestion
        case .elicitation: .form(accepted: false, values: [:])
        }
    }

    // MARK: Deciding

    /// What a wish comes to for the request it is about.
    private enum Settlement {
        /// Not done, and why. The decision stays pending.
        case refused(String)
        /// Stored as `status`, then `answer` is written. `answered` is a question as it is
        /// stored: with the user's picks and nothing secret.
        case settled(DecisionStatus, by: DecidedBy, reason: String?, answered: QuestionPrompt?, answer: ApprovalAnswer)
    }

    /// The user's answers (or, with nil, their skip) to a pending question.
    func answerQuestion(id: UUID, answers: [QuestionAnswer]?) async -> [ServerMessage] {
        guard pendingDecision(id)?.toolName == QuestionLimits.toolName else { return [.error(Self.notAQuestionError)] }
        return await decide(id: id, DecisionWish(verdict: answers == nil ? .deny : .allow, answers: answers))
    }

    /// Decides a pending decision and answers the request it holds.
    ///
    /// - The first decision wins: deciding again, or deciding one that expired, returns the
    ///   record as it is to this client only and changes nothing.
    /// - A pending record whose request nothing holds (no live agent waits on it) expires.
    /// - A wish that does not fit is refused: the decision stays pending and held, and goes
    ///   back to this client with the error, so its card returns at once.
    /// - Otherwise the record is stored, announced, and then the answer is written.
    func decide(id: UUID, _ wish: DecisionWish) async -> [ServerMessage] {
        let found: DecisionRecord?
        do {
            found = try store.decision(id: id)
        } catch {
            log("host: deciding failed: \(error)")
            return [.error(HostErrorText.storeFailure)]
        }
        guard let record = found else { return [.error(Self.unknownDecision)] }
        guard record.status == .pending else { return [.event(seq: lastSeq, .decisionResolved(record))] }
        // Taken by the decision's own id: the session and the request are the ones it was
        // held with, whatever the record says.
        guard let taken = pending.take(decision: id), let driver = registry.session(taken.sessionId) else {
            expireDecision(id, reason: Self.agentGoneReason)
            // With nothing pending any more its session no longer waits on the user.
            try? settle(sessionId: record.sessionId)
            return [.error(Self.unknownDecision)]
        }
        let stillPending: [ServerMessage] = [.event(seq: lastSeq, .decisionResolved(record))]
        switch Self.settlement(of: record, for: taken.request, wish) {
        case .refused(let why):
            pending.add(taken.request, decision: id, sessionId: taken.sessionId)
            return [.error(why)] + stillPending
        case .settled(let status, let decider, let reason, let answered, let answer):
            let resolved: DecisionRecord
            do {
                resolved = try store.settle(id: id, as: status, by: decider, reason: reason, answered: answered, at: clock())
            } catch {
                pending.add(taken.request, decision: id, sessionId: taken.sessionId)
                log("host: deciding failed: \(error)")
                return [.error(HostErrorText.storeFailure)] + stillPending
            }
            announceResolution(resolved)
            return await deliver(answer, to: taken.request, of: taken.sessionId, driver: driver)
        }
    }

    /// What `wish` comes to. A deny is always possible. An allow needs a record that could
    /// be approved from the start, a request that still reads exactly as that record shows
    /// it, and an answer that fits (`ApprovalBroker.answer`); a request that changed since it
    /// was shown is denied, with a reason the user reads.
    private static func settlement(of record: DecisionRecord, for request: ApprovalRequest, _ wish: DecisionWish) -> Settlement {
        let note = wish.message.map { TextSanitizer.plain($0, maxLength: maxMessageLength) }
        let isQuestion = record.toolName == QuestionLimits.toolName
        guard wish.verdict == .allow else {
            let reason = isQuestion ? note ?? QuestionLimits.skippedReason : note
            return .settled(.denied, by: wish.decider, reason: reason, answered: nil, answer: refusal(of: request, message: reason))
        }
        // A question is answered, never approved, and only with answers that fit it.
        var (stored, given): (QuestionPrompt?, QuestionPrompt?) = (nil, record.question)
        if isQuestion {
            guard let answers = wish.answers else { return .refused(answerInAppError) }
            guard let question = record.question, let tidy = question.validated(answers) else {
                return .refused(invalidAnswerError)
            }
            (stored, given) = (question.answered(withoutSecrets(tidy, of: question)), question.answered(answers))
        }
        guard !record.detailTruncated else { return .refused(denyOnlyError) }
        // Missing values are never read as an empty form (a page to open has no fields).
        guard record.form.map(\.fields.isEmpty) ?? true || wish.form != nil else { return .refused(formValuesError) }
        let shown = ApprovalBroker.shown(request)
        guard !shown.denyOnly, shown.toolName == record.toolName, shown.detail == record.detail, shown.notes == record.notes
        else {
            return .settled(
                .denied, by: .rule(changedRule), reason: changedReason, answered: nil,
                answer: refusal(of: request, message: changedReason))
        }
        // The broker judges the decision as it would be stored, with the answers as given.
        let allowed = record.resolved(as: .allowed, by: wish.decider, question: given)
        guard let answer = ApprovalBroker.answer(
            for: allowed, request: request, scope: wish.scope, form: wish.form, switchMode: wish.switchMode)
        else { return .refused(doesNotFitError) }
        // A question's answers go as the user gave them: the driver checks them again and
        // cleans every one but a secret, which reaches the agent as typed.
        let sent: ApprovalAnswer = if case .answers = answer, let answers = wish.answers { .answers(answers) } else { answer }
        return .settled(.allowed, by: wish.decider, reason: note, answered: stored, answer: sent)
    }

    /// `answers` as they are stored and shown: a secret's typed text is replaced.
    static func withoutSecrets(_ answers: [QuestionAnswer], of question: QuestionPrompt) -> [QuestionAnswer] {
        zip(question.items, answers).map { item, answer in
            item.secret && answer.other != nil ? QuestionAnswer(selected: answer.selected, other: secretPlaceholder) : answer
        }
    }

    /// Writes the answer of a decision that is stored. A plan approved with a mode switch
    /// moves the session's mode once the answer is written.
    private func deliver(
        _ answer: ApprovalAnswer, to request: ApprovalRequest, of sessionId: String, driver: any AgentSession
    ) async -> [ServerMessage] {
        do throws(AgentFailure) {
            try await driver.answer(request.id, with: answer)
        } catch {
            return await undelivered(request, of: sessionId, failure: error)
        }
        if case .allow(_, let mode?) = answer, let session = try? session(sessionId) {
            _ = commit(SessionDelta(mode: mode), to: session.with(backgroundTasks: backgroundTasks[sessionId]))
        }
        return []
    }

    /// The decision is stored and its answer did not reach the agent: the client that
    /// decided is told. Unless the driver says the request is closed, the agent may still
    /// wait, so the request is asked again as a new decision (a resolved record never
    /// changes), unless its driver already asked again or is gone.
    private func undelivered(_ request: ApprovalRequest, of sessionId: String, failure: AgentFailure) async -> [ServerMessage] {
        log("host: an answer for session \(sessionId) was not delivered (\(ClaudeSession.code(of: failure)))")
        let closed = if case .refused(let code) = failure { Self.closedRequestCodes.contains(code) } else { false }
        if !closed, !pending.holds(request.id, sessionId: sessionId), let session = try? session(sessionId) {
            await approvalArrived(request, session: session)
        }
        return [.error(Self.notDeliveredError)]
    }

    // MARK: Interrupting and expiring

    /// The user's interrupt. A session with a live agent is interrupted through its driver,
    /// and what it had pending expires at once: a late answer finds nothing to answer.
    /// Any other session is one the terminal engine still runs.
    func interruptTurn(of session: SessionInfo) async throws {
        guard let driver = registry.session(session.id) else { return try await interrupt(session) }
        try await driver.interrupt()
        expireDecisions(of: session, reason: Self.turnInterruptedReason)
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

    /// Expires one pending decision and tells clients. Whoever calls it settles the session.
    func expireDecision(_ id: UUID, reason: String) {
        do {
            try store.expire(id: id, at: clock(), reason: reason)
            if let record = try store.decision(id: id) { try emit(.decisionResolved(record)) }
        } catch {
            log("host: expiring a decision failed: \(error)")
        }
    }

    /// Nil also when the store cannot be read: nothing is decided then.
    func pendingDecision(_ id: UUID) -> DecisionRecord? {
        (try? store.pendingDecisions())?.first { $0.id == id }
    }

    /// The decision a refused `decide` named, when it is still pending: for the client that
    /// asked, whose card comes back at once.
    func stillPending(_ message: ClientMessage) -> [ServerMessage] {
        guard case .decide(let id, _, _, _, _, _, _) = message, let record = pendingDecision(id) else { return [] }
        return [.event(seq: lastSeq, .decisionResolved(record))]
    }

    // MARK: - Test hooks

    var heldRequestCount: Int { pending.count }
}

extension DecisionRecord {
    /// The same record as it would be once resolved. Never stored: the store resolves its own.
    func resolved(as status: DecisionStatus, by decider: DecidedBy, question: QuestionPrompt?) -> DecisionRecord {
        DecisionRecord(
            id: id, sessionId: sessionId, requestId: requestId, toolName: toolName, headline: headline, detail: detail,
            status: status, decidedBy: decider, reason: reason, createdAt: createdAt, decidedAt: decidedAt,
            ruleReason: ruleReason, detailTruncated: detailTruncated, question: question, plan: plan, form: form,
            offersSessionScope: offersSessionScope, notes: notes)
    }
}

/// What an older client cannot show, it cannot approve.
extension HostEngine {
    /// The first protocol version whose clients draw `DecisionRecord.notes` on the card.
    static let notesProtocol = 3
    static let notesNeedUpdate = "Not approved: this version of Octopod cannot show the whole request. Update it, or deny."

    /// The refusal of an approve that `client` cannot have read in full: the record has
    /// notes (what changes how a command runs), and the client announced a protocol from
    /// before cards drew them, or none. Such a client shows the detail alone, so its
    /// Approve would approve more than its user saw. Nil for every other message, and for a
    /// caller inside the host (no connection).
    func notesRefusal(_ message: ClientMessage, client: ClientOutbox?) -> ServerMessage? {
        guard let client, case .decide(let id, .allow, _, _, _, _, _) = message,
              (client.protocolVersion ?? 0) < Self.notesProtocol, pendingDecision(id)?.notes.isEmpty == false
        else { return nil }
        log("host: refused an approval from a client that cannot show the request's notes")
        return .error(Self.notesNeedUpdate)
    }
}
