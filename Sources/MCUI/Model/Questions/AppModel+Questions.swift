import Foundation
import MCProtocol

/// Answering Claude's questions (`AskUserQuestion`) from a question card: picks, "Other…"
/// text, Submit and Skip, and the keys (`1`–`4` pick, Escape skips). An answer goes to the
/// host as `answerQuestion`, only while the link is up (it is never queued), and at most
/// once per question; the card leaves at once and `decisionResolved` reconciles.
extension AppModel {
    /// Answers are sent live only: a question is not something to answer later blind.
    public var canAnswer: Bool {
        connection == .connected
    }

    /// The draft of a pending question card; empty until the user picks or types.
    public func questionDraft(for id: UUID) -> QuestionDraft {
        questionDrafts[id] ?? QuestionDraft(sections: sanitized[id]?.question?.sections.count ?? 0)
    }

    /// Clicks an option. A multiple-choice section toggles it; a single-choice one takes it
    /// (clearing typed text) and moves the keys on to the next section. A card with one
    /// single-choice question is answered by the click.
    public func pick(option: Int, section: Int, in id: UUID) {
        guard let question = sanitized[id]?.question, question.sections.indices.contains(section),
              question.sections[section].options.indices.contains(option)
        else { return }
        var draft = questionDraft(for: id)
        if question.sections[section].multiSelect {
            draft.picks[section].formSymmetricDifference([option])
            draft.active = section
        } else {
            draft.picks[section] = [option]
            draft.other[section] = ""
            draft.active = min(section + 1, question.sections.count - 1)
        }
        questionDrafts[id] = draft
        if question.answersOnClick {
            submitQuestion(id: id)
        }
    }

    /// The "Other…" text of a section; typing in a single-choice section replaces its pick.
    public func setOther(_ text: String, section: Int, in id: UUID) {
        guard let question = sanitized[id]?.question, question.sections.indices.contains(section) else { return }
        var draft = questionDraft(for: id)
        draft.other[section] = String(text.prefix(QuestionLimits.maxOther))
        if !question.sections[section].multiSelect, !text.trimmingCharacters(in: .whitespaces).isEmpty {
            draft.picks[section] = []
        }
        draft.active = section
        questionDrafts[id] = draft
    }

    /// Every question has an answer that fits it, and the answer can be sent now.
    public func canSubmitQuestion(_ id: UUID) -> Bool {
        validatedAnswers(id) != nil
    }

    /// Sends the answers; nothing when they do not fit yet or one was already sent.
    public func submitQuestion(id: UUID) {
        guard let found = validatedAnswers(id) else { return }
        finish(found.record, verdict: .allow, sending: .answerQuestion(id: id, answers: found.answers))
    }

    /// Lets Claude carry on without an answer.
    public func skipQuestion(id: UUID) {
        guard canAnswer, inFlight[id] == nil,
              let record = pending.first(where: { $0.id == id && $0.toolName == QuestionLimits.toolName })
        else { return }
        finish(record, verdict: .deny, sending: .answerQuestion(id: id, answers: nil))
    }

    private func validatedAnswers(_ id: UUID) -> (record: DecisionRecord, answers: [QuestionAnswer])? {
        guard canAnswer, inFlight[id] == nil, let record = pending.first(where: { $0.id == id }),
              let answers = record.question?.validated(questionDraft(for: id).answers)
        else { return nil }
        return (record, answers)
    }

    private func finish(_ record: DecisionRecord, verdict: Verdict, sending message: ClientMessage) {
        // The draft stays while the answer is in flight: a lost one brings the card back as it was.
        editingFields.remove(.questionOther)
        // Answers are not kept: a lost one is never re-sent as a bare verdict.
        removeOptimistically(record, verdict: verdict, message: nil, resendable: false)
        onSend(message)
    }

    // MARK: Keys

    /// The question card the keys act on: the decision keys' card, when it is a question.
    var focusedQuestionCard: DecisionCardModel? {
        decidableCard.flatMap { $0.question == nil ? nil : $0 }
    }

    /// `1`–`4` pick that option in the card's active section, unless a text input has the
    /// keyboard. False when the key is not one of them or no question card is focused.
    func handleQuestionKey(_ input: KeyInput) -> Bool {
        guard input.modifiers.isEmpty, !isTextInputFocused,
              let number = input.key.wholeNumberValue, (1...QuestionLimits.maxOptions).contains(number),
              let card = focusedQuestionCard
        else { return false }
        pick(option: number - 1, section: questionDraft(for: card.id).active, in: card.id)
        return true
    }

    /// Escape on a question card, with nothing else to close: skip it.
    func skipFocusedQuestion() -> Bool {
        guard let card = focusedQuestionCard else { return false }
        skipQuestion(id: card.id)
        return true
    }
}
