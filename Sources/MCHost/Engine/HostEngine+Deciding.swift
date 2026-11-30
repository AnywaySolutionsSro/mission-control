import Foundation
import MCCore
import MCProtocol

/// Deciding: what a client's or the phone's wish for a pending decision comes to, and the
/// one answer its request then gets (`HostEngine+Approvals` says what holds on this path).
extension HostEngine {
    // MARK: Deciding

    /// The notice for an allow "for this session" that was given once (`scopeNotice`).
    static let onceOnlyNotice = "Allowed this time only: this request can't be allowed for the whole session."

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
    ///   record as it is (`ServerMessage.decisionState`) to this client only and changes nothing.
    /// - A pending record whose request nothing holds (no live agent waits on it) expires.
    /// - A wish that does not fit is refused: the decision stays pending and held, and goes
    ///   back to this client with the error as `decisionState`, which the client applies
    ///   whatever its seq, so its card returns at once.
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
        guard record.status == .pending else { return [.decisionState(record)] }
        // Taken by the decision's own id: the session and the request are the ones it was
        // held with, whatever the record says.
        guard let taken = pending.take(decision: id), let driver = registry.session(taken.sessionId) else {
            expireDecision(id, reason: Self.agentGoneReason)
            // With nothing pending any more its session no longer waits on the user.
            try? settle(sessionId: record.sessionId)
            return [.error(Self.unknownDecision)]
        }
        let stillPending: [ServerMessage] = [.decisionState(record)]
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
            // Something else resolved it first (another writer of the store): its record
            // stands, and this decision writes nothing.
            guard resolved.status == status else { return [.decisionState(resolved)] }
            announceResolution(resolved)
            let replies = await deliver(answer, to: taken.request, of: taken.sessionId, driver: driver)
            return replies + Self.scopeNotice(asked: wish.scope, given: answer)
        }
    }
}

extension HostEngine {
    /// "For this session" asked of a request that offered no session scope is allowed once:
    /// the client that asked is told so, with a coded notice.
    static func scopeNotice(asked: DecisionScope?, given answer: ApprovalAnswer) -> [ServerMessage] {
        guard asked == .session, case .allow(.once, _) = answer else { return [] }
        return [.error(onceOnlyNotice)]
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
        guard ApprovalBroker.matches(record, request) else {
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

    /// Writes the answer of a decision that is stored, for the request it was made for
    /// (`ApprovalRequest.digest`). A plan approved with a mode switch is allowed first; the
    /// engine then asks the agent for the mode, and the session's mode moves only when the
    /// agent took it. A switch the agent refuses leaves a notice, and the plan approved.
    private func deliver(
        _ answer: ApprovalAnswer, to request: ApprovalRequest, of sessionId: String, driver: any AgentSession
    ) async -> [ServerMessage] {
        var (sent, mode): (ApprovalAnswer, PermissionMode?) = (answer, nil)
        if case .allow(let scope, let wanted?) = answer { (sent, mode) = (.allow(scope: scope, switchMode: nil), wanted) }
        do throws(AgentFailure) {
            try await driver.answer(request.id, digest: request.digest, with: sent)
        } catch {
            return await undelivered(request, of: sessionId, failure: error)
        }
        guard let mode else { return [] }
        do throws(AgentFailure) {
            try await driver.apply(.mode(mode))
        } catch {
            log("host: the agent of session \(sessionId) did not switch its mode (\(error.logWord))")
            await note(Self.modeSwitchFailedNotice, in: sessionId)
            return []
        }
        modeChosen(mode, of: sessionId)
        return []
    }

    /// The user chose `mode` with the plan and the agent took it: the session's own mode
    /// moves (an agent's event never moves it), and clients hear of it.
    private func modeChosen(_ mode: PermissionMode, of sessionId: String) {
        do {
            guard let session = try session(sessionId), session.permissionMode != mode else { return }
            let updated = session.with(permissionMode: mode).with(backgroundTasks: backgroundTasks[sessionId])
            try store.upsert(updated)
            drive.agentModes[sessionId] = mode
            try emit(.sessionUpdated(updated))
        } catch {
            log("host: storing the mode of session \(sessionId) failed: \(error)")
        }
    }

    /// The decision is stored and its answer did not reach the agent: the client that
    /// decided is told. Unless the driver says the request is closed, the agent may still
    /// wait, so the request is asked again as a new decision (a resolved record never
    /// changes), unless its driver already asked again or is gone. It is asked whatever the
    /// rules say now: what the user decided once is never a rule's to answer.
    private func undelivered(_ request: ApprovalRequest, of sessionId: String, failure: AgentFailure) async -> [ServerMessage] {
        log("host: an answer for session \(sessionId) was not delivered (\(failure.logWord))")
        let closed = if case .refused(let code) = failure { Self.closedRequestCodes.contains(code) } else { false }
        if !closed, !pending.holds(request.id, sessionId: sessionId), let session = try? session(sessionId) {
            await approvalArrived(request, session: session, asking: true)
        }
        return [.error(Self.notDeliveredError)]
    }

    // MARK: Interrupting and expiring

    /// The user's interrupt. For a session with a live agent, what it had pending is let go
    /// of and expires first, and only then is the driver asked to interrupt: a decision that
    /// arrives while the interrupt is under way finds nothing to answer. A session without a
    /// live agent has no turn to interrupt.
    func interruptTurn(of session: SessionInfo) async throws {
        // A collection's driver runs no turn: it reads what an agent that is gone did.
        guard !drive.collecting.contains(session.id), let driver = registry.session(session.id) else { return }
        expireDecisions(of: session, reason: Self.turnInterruptedReason)
        try await driver.interrupt()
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
        return [.decisionState(record)]
    }

    // MARK: - Test hooks

    var heldRequestCount: Int { pending.count }
}

extension SessionInfo {
    /// The same session in another permission mode.
    func with(permissionMode mode: PermissionMode) -> SessionInfo {
        SessionInfo(
            id: id, name: name, projectPath: projectPath, status: status, lastActivity: lastActivity, task: task,
            agent: agent, permissionMode: mode, model: model,
            contextUsedPercent: contextUsedPercent, costUSD: costUSD,
            backgroundTasks: backgroundTasks, title: title, drive: drive, restriction: restriction)
    }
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

/// What a client cannot show, it cannot approve.
extension HostEngine {
    static let notesNeedUpdate = "Not approved: this version of Octopod cannot show the whole request. Update it, or deny."

    /// The refusal of an approve that `client` cannot have read in full: the record has
    /// notes (what changes how a command runs, what "for this session" adds), and the
    /// client did not announce `ClientFeature.notesCards` in its `hello`, or sent none. Such
    /// a client shows the detail alone, so its Approve would approve more than its user saw.
    /// Nil for every other message, and for a caller inside the host (no connection). When
    /// the store cannot say whether the record has notes, such an approval is refused.
    func notesRefusal(_ message: ClientMessage, client: ClientOutbox?) -> ServerMessage? {
        guard let client, case .decide(let id, .allow, _, _, _, _, _) = message, !client.features.contains(.notesCards) else {
            return nil
        }
        let record: DecisionRecord?
        do {
            record = try store.pendingDecisions().first { $0.id == id }
        } catch {
            log("host: refused an approval whose notes the store could not tell: \(error)")
            return .error(HostErrorText.storeFailure)
        }
        guard record?.notes.isEmpty == false else { return nil }
        log("host: refused an approval from a client that cannot show the request's notes")
        return .error(Self.notesNeedUpdate)
    }
}
