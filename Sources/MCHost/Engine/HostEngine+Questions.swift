import Foundation
import MCProtocol

/// An agent's `AskUserQuestion`: a question for the user, never a permission.
///
/// The hook path turns it into a pending decision carrying the parsed question, whatever
/// the rules or the session's permission mode say. The user's answer comes back as
/// `answerQuestion` and goes to the hook as an allow whose `updatedInput` is Claude's own
/// input plus `answers` (the documented way to answer it from a hook); a skip goes as a
/// deny whose message tells Claude the user skipped. Approve never answers a question,
/// and the phone never does either.
extension HostEngine {
    /// `DecisionRecord.ruleReason` of a question: "Claude asks you", "Codex asks you".
    public static func questionReason(_ agent: AgentKind) -> String {
        Headline.agentName(agent) + " asks you"
    }
    /// The reason of a question whose input this app cannot show.
    public static let unreadableQuestionReason = "a question the app cannot show · answer in the terminal"
    static let answerInAppError = "a question is answered, not approved: update Octopod"
    static let notAQuestionError = "not a pending question"
    static let invalidAnswerError = "that answer does not fit the question"

    /// Records the question as pending for the user and waits for the answer.
    func ask(_ envelope: HookEnvelope, input: JSONValue, in session: SessionInfo) async throws -> HookReply {
        let project = URL(fileURLWithPath: session.projectPath).lastPathComponent
        let question = QuestionPrompt.parse(toolInput: input)
        let detail = question.map { Headline.Detail(text: $0.plainText, truncated: false) }
            ?? Headline.detail(toolName: QuestionLimits.toolName, input: input)
        let record = DecisionRecord(
            id: UUID(), sessionId: session.id, requestId: envelope.requestId.uuidString,
            toolName: QuestionLimits.toolName, headline: Headline.question(question, project: project, agent: session.agent),
            detail: detail.text, status: .pending, decidedBy: nil, reason: nil, createdAt: clock(), decidedAt: nil,
            ruleReason: question == nil ? Self.unreadableQuestionReason : Self.questionReason(session.agent),
            detailTruncated: detail.truncated, question: question
        )
        try store.insert(record)
        try announce(record, in: session)
        notifyPhone(of: record, tool: QuestionLimits.toolName, project: project)
        waiters.note(input: question == nil ? nil : input, for: record.id)
        return await wait(for: record.id, requestId: envelope.requestId)
    }

    /// The hook's reply for an answered question: allow with Claude's input plus the
    /// answers. Without the input (no hook attached since the host started) or answers,
    /// no verdict: Claude then shows its own prompt.
    static func answerReply(for record: DecisionRecord, input: JSONValue?) -> HookReply {
        let requestId = UUID(uuidString: record.requestId)
        guard let answers = record.question?.answers, let input,
              let updated = QuestionPrompt.updatedInput(raw: input, answers: answers)
        else { return HookReply(verdict: nil, message: nil, requestId: requestId) }
        return HookReply(verdict: .allow, message: nil, requestId: requestId, updatedInput: updated)
    }

    /// `decide` from a client: a question can be skipped (deny) but never approved, since
    /// an allow without answers would answer nothing.
    func decideChecked(id: UUID, verdict: Verdict, message: String?) -> [ServerMessage] {
        guard pendingQuestion(id) != nil else { return decide(id: id, verdict: verdict, message: message) }
        guard verdict == .deny else { return [.error(Self.answerInAppError)] }
        return decide(id: id, verdict: .deny, message: message ?? QuestionLimits.skippedReason)
    }

    /// The user's answers (or, with nil, their skip) to a pending question.
    func answerQuestion(id: UUID, answers: [QuestionAnswer]?) -> [ServerMessage] {
        guard let record = pendingQuestion(id) else { return [.error(Self.notAQuestionError)] }
        guard let answers else { return decide(id: id, verdict: .deny, message: QuestionLimits.skippedReason) }
        guard let question = record.question, let tidy = question.validated(answers) else {
            return [.error(Self.invalidAnswerError)]
        }
        do {
            let answered = try store.answer(id: id, question: question.answered(tidy), at: clock())
            let input = waiters.input(for: id)
            for waiter in waiters.removeAll(for: id) {
                waiter.resume(returning: Self.reply(for: answered, input: input))
            }
            announceResolution(answered)
            return []
        } catch {
            log("host: answering a question failed: \(error)")
            return [.error(HostErrorText.storeFailure)]
        }
    }

    /// The pending decision `id` when it is a question; nil also when the store fails.
    private func pendingQuestion(_ id: UUID) -> DecisionRecord? {
        (try? store.pendingDecisions())?.first { $0.id == id && $0.toolName == QuestionLimits.toolName }
    }
}

extension Headline {
    /// The session's agent as people read it: "Claude", "Codex", or "The agent".
    static func agentName(_ agent: AgentKind) -> String {
        switch agent {
        case .claude: "Claude"
        case .codex: "Codex"
        case .unknown: "The agent"
        }
    }

    /// "<project> · Claude asks: <first question>", plain text, naming the session's agent.
    static func question(_ question: QuestionPrompt?, project: String, agent: AgentKind) -> String {
        let first = question?.items.first.map { ": " + $0.question } ?? " a question"
        return TextSanitizer.plain(project + " · " + agentName(agent) + " asks" + first, maxLength: maxLength)
    }

    /// The phone push for a question: never its text (it passes through the ntfy server),
    /// nor which agent asks.
    static func questionNotification(project: String) -> String {
        TextSanitizer.plain(project + " · a question for you · answer in the app", maxLength: maxLength)
    }
}
