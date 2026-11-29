import Foundation
import MCProtocol

/// The answers to app-server's requests (spec §4.3, §5, §7.1).
///
/// An answer goes out only for a request the live process sent and that is still open, and
/// once. An allow, a question's answers and an accepted form need a request that was shown
/// in full, and what Codex offered is read again from the request itself when the answer
/// is built. An answer that does not fit its request is refused and the request stays
/// open. No error path writes an allow, and no case here can carry an amendment decision.
extension CodexSession {
    static let unknownRequest = "unknown request"
    /// The request was open once and has its answer: from this session, or in its journal.
    static let alreadyAnswered = "already answered"
    /// Answered requests that are remembered, and refusals one fold may owe.
    static let maxClosedRequests = 1_024
    static let maxOwedRefusals = 128
    /// An answer to this request was written and may have reached the process: only that
    /// same answer may be written again.
    static let answerPending = "answer pending"
    static let doesNotFit = "answer does not fit the request"
    static let denyOnly = "the request can only be denied"
    static let sessionNotOffered = "session scope was not offered"
    /// The id is open, but for another request than the one the answer was made for.
    static let requestChanged = "request changed"
    private static let acceptAction = "accept"
    private static let declineAction = "decline"
    /// A granted permission lasts for the turn. Octopod never grants one for the session.
    private static let turnScope = "turn"
    /// The elicitation mode that names a page to open.
    private static let urlMode = "url"

    /// The requests that wait for an answer, oldest first.
    public var openRequests: [AgentRequestID] {
        mapper.open.map { AgentRequestID(raw: $0.key) }
    }

    /// The requests that have their answer, oldest first, the most recent
    /// `maxClosedRequests`: answered by this session, or by an earlier host according to the
    /// journal. An engine that restored a session resolves its own records with these.
    public var answeredRequests: [AgentRequestID] {
        closed.all.map { AgentRequestID(raw: $0) }
    }

    /// app-server asks under `id`. When that id has an answer already, it uses the id
    /// again: this request has none yet. Its answer is another write than the first, because
    /// the write's id is made from the request's line too (`writeId(of:)`).
    func reopened(_ id: String) {
        closed.remove(id)
        pendingAnswers[id] = nil
    }

    /// Answers an open request, once, and writes nothing for any other id. An id that has
    /// its answer already throws `refused("already answered")`; one that is not open for any
    /// other reason (never sent, withdrawn by Codex) throws `refused("unknown request")`.
    ///
    /// Under a broker a write can fail and still have reached the process. The request is
    /// then shown again, and takes only the answer that was written: the broker applies that
    /// write once. Any other answer throws `refused("answer pending")`.
    ///
    /// The request stops being open before its answer is written, so Codex's
    /// `serverRequest/resolved` for it withdraws nothing. If the write then fails, the
    /// request is open again and is shown again (`approval`), or is withdrawn
    /// (`approvalCancelled`) when it can no longer be answered: it is never lost unseen.
    ///
    /// With a `digest`, the open request must be the one shown with it: Codex may have
    /// closed that one and sent another under the same id, which is then refused
    /// (`refused("request changed")`) and stays open.
    public func answer(_ id: AgentRequestID, digest: String?, with answer: ApprovalAnswer) async throws(AgentFailure) {
        try requireRunning()
        guard let open = mapper.open.first(where: { $0.key == id.raw }), let asked = shown[id.raw] else {
            throw .refused(closed.contains(id.raw) ? Self.alreadyAnswered : Self.unknownRequest)
        }
        if let digest, digest != asked.digest { throw .refused(Self.requestChanged) }
        let live = (thread: mapper.threadId, turn: mapper.activeTurnId)
        let result = try Self.reply(to: open.request, shown: asked, with: answer, live: live)
        if let pending = pendingAnswers[id.raw], pending != result { throw .refused(Self.answerPending) }
        _ = mapper.takeRequest(id)
        shown[id.raw] = nil
        answering[id.raw] = false
        do {
            try await write(.result(id: open.id, result), name: "answer")
        } catch {
            let closed = answering[id.raw] == true
            answering[id.raw] = nil
            resurface(open, asked, closed: closed)
            // Set after the request is shown again: showing it forgets an earlier answer.
            pendingAnswers[id.raw] = mayHaveLanded(error) && shown[id.raw] != nil ? result : nil
            throw error
        }
        answering[id.raw] = nil
        pendingAnswers[id.raw] = nil
        closed.insert(id.raw)
        count("answered")
        await floorMoved()
    }

    /// Puts back a request whose answer was not written.
    /// - Nothing is shown for a session that ended (its end withdrew everything) or when
    ///   Codex sent the id again meanwhile (the new request stands).
    /// - It is withdrawn (`approvalCancelled`) when Codex closed it meanwhile or its turn ended.
    /// - It is withdrawn and declined when as many requests are open as may be.
    private func resurface(_ open: CodexEventMapper.OpenRequest, _ asked: ApprovalRequest, closed: Bool) {
        guard phase == .running, failure == nil, !mapper.open.contains(where: { $0.key == open.key }) else { return }
        guard !closed, open.turnId == nil || open.turnId == mapper.activeTurnId else {
            return publish([.approvalCancelled(asked.id)])
        }
        guard mapper.open.count < CodexEventMapper.maxOpenRequests else {
            refuse([mapper.automaticReply(to: open.request, id: open.id)])
            return publish([.approvalCancelled(asked.id)])
        }
        mapper.open.append(open)
        publish([.approval(asked)])
    }

    // MARK: Replies

    /// The result for `answer` to `request`, or `refused` when the answer does not fit it.
    /// `live` is the session's thread and the turn that runs now.
    static func reply(
        to request: CodexServerRequest, shown: ApprovalRequest, with answer: ApprovalAnswer, live: (thread: String?, turn: String?)
    ) throws(AgentFailure) -> JSONValue {
        switch (request, answer) {
        case (.commandApproval, .deny), (.fileChangeApproval, .deny):
            return CodexApprovalDecision.decline.result
        case (.commandApproval(let approval), .allow(let scope, nil)):
            return try decision(approval, scope: scope, shown).result
        case (.fileChangeApproval(let approval), .allow(.once, nil)):
            // The patch is the one of this thread's running turn, as when it was shown.
            guard shown.readable, approval.threadId == live.thread, approval.turnId == live.turn else { throw .refused(denyOnly) }
            return CodexApprovalDecision.accept.result
        case (.permissionsApproval, .deny):
            return permissions(granting: [:])
        case (.permissionsApproval(let approval), .allow(.once, nil)):
            guard shown.readable, case .object(let asked) = approval.permissions else { throw .refused(denyOnly) }
            return permissions(granting: asked.filter { $0.value != .null })
        case (.userInput, .deny), (.userInput, .skipQuestion):
            return .object(["answers": .object([:])])
        case (.userInput(let input), .answers(let given)):
            return try answers(to: input, given, shown)
        case (.elicitation, .deny), (.elicitation, .form(accepted: false, _)):
            return elicitation(declineAction, content: nil)
        case (.elicitation, .allow(.once, nil)):
            guard case .tool = shown.kind else { throw .refused(doesNotFit) }
            guard shown.readable else { throw .refused(denyOnly) }
            return elicitation(acceptAction, content: nil)
        case (.elicitation(let asked), .form(accepted: true, let values)):
            return try accepted(asked, values, shown)
        default:
            throw .refused(doesNotFit)
        }
    }

    /// `accept` or `acceptForSession` for a command. Both need the request shown in full and
    /// `accept` among what Codex offers; the session also needs `acceptForSession` offered.
    private static func decision(_ approval: CodexCommandApproval, scope: DecisionScope, _ shown: ApprovalRequest)
        throws(AgentFailure) -> CodexApprovalDecision {
        let offered = approval.availableDecisions
        guard shown.readable, offered?.contains(.accept) ?? true else { throw .refused(denyOnly) }
        guard scope == .session else { return .accept }
        guard shown.offersSessionScope, offered?.contains(.acceptForSession) == true else { throw .refused(sessionNotOffered) }
        return .acceptForSession
    }

    /// `{permissions, scope}`: what was asked, for this turn, or nothing.
    private static func permissions(granting granted: [String: JSONValue]) -> JSONValue {
        .object(["permissions": .object(granted), "scope": .string(turnScope)])
    }

    private static func elicitation(_ action: String, content: JSONValue?) -> JSONValue {
        .object(["action": .string(action), "content": content ?? .null, "_meta": .null])
    }

    /// An accepted form or page. The values must fit the form that was shown, and the form
    /// must carry the whole of the server's message.
    private static func accepted(_ asked: CodexElicitation, _ values: [String: JSONValue], _ shown: ApprovalRequest)
        throws(AgentFailure) -> JSONValue {
        guard shown.readable, case .elicitation(_, _, let form?, _) = shown.kind,
              FormSchema.carries(form, message: asked.message, url: asked.mode == urlMode ? asked.url : nil),
              let checked = FormSchema.validated(values, for: form)
        else { throw .refused(doesNotFit) }
        // A page to open has no fields, and its acceptance no content.
        return elicitation(acceptAction, content: form.fields.isEmpty ? nil : .object(checked))
    }

    /// `{answers: {<question id>: {answers: [...]}}}`: for each question the labels picked,
    /// exactly as Codex sent them, then the typed text. A secret's text goes as it was typed
    /// (it is never cleaned, stored or logged); any other is plain, single-line text. Typed
    /// text is taken only where the question allows it.
    private static func answers(to input: CodexUserInputRequest, _ given: [QuestionAnswer], _ shown: ApprovalRequest)
        throws(AgentFailure) -> JSONValue {
        guard shown.readable, case .question(let prompt?, _) = shown.kind, let tidy = prompt.validated(given),
              tidy.count == input.questions.count
        else { throw .refused(doesNotFit) }
        var members: [String: JSONValue] = [:]
        for (index, question) in input.questions.enumerated() {
            let picks = tidy[index].selected
            let typed = question.isSecret && tidy[index].other != nil ? given[index].other : tidy[index].other
            guard picks.allSatisfy(question.options.indices.contains), typed == nil || question.isOther || question.options.isEmpty else {
                throw .refused(doesNotFit)
            }
            let said = picks.map { question.options[$0].label } + [typed].compactMap { $0 }
            members[question.id] = .object(["answers": .array(said.map(JSONValue.string))])
        }
        // Two questions with one id cannot both be answered.
        guard members.count == input.questions.count else { throw .refused(doesNotFit) }
        return .object(["answers": .object(members)])
    }
}
