import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// W3-ASK: Claude's `AskUserQuestion` as a question card: picks, "Other…", Submit, Skip and
/// keys, answered with `answerQuestion` and never approved.
enum QuestionUIFixtures {
    static let session = "s-7f3a"

    static func option(_ label: String, _ description: String? = nil, recommended: Bool = false) -> QuestionOption {
        QuestionOption(label: label, description: description, recommended: recommended)
    }

    static let restore = QuestionPrompt(items: [
        QuestionItem(
            question: "The gateway is off. Turn it back on?", header: "Restore",
            options: [
                option("Turn gateway back on now", "Restores traffic at once; the queue drains in about a minute",
                       recommended: true),
                option("Leave it off", "Keep it off while you investigate the spike"),
                option("Turn it on in maintenance mode", "Only health checks get through"),
            ],
            multiSelect: false),
    ])

    static let targets = QuestionPrompt(items: [
        QuestionItem(
            question: "Which environments should get the fix?", header: "Targets",
            options: [option("Staging", "Deploys in two minutes"), option("Production", "Needs the change window"),
                      option("Preview apps")],
            multiSelect: true),
    ])

    static let plan = QuestionPrompt(items: [
        QuestionItem(question: "Which database?", header: "Database",
                     options: [option("Postgres", recommended: true), option("SQLite")], multiSelect: false),
        QuestionItem(question: "Which extras?", header: "Extras",
                     options: [option("Auth"), option("Billing"), option("Emails")], multiSelect: true),
    ])

    static func record(_ n: Int, _ prompt: QuestionPrompt?, session: String = session, age: TimeInterval = 40) -> DecisionRecord {
        DecisionRecord(
            id: Fixtures.id(n), sessionId: session, requestId: "r-\(n)", toolName: "AskUserQuestion",
            headline: "atelier · Claude asks: " + (prompt?.items.first?.question ?? "a question"),
            detail: prompt?.plainText ?? "{}", status: .pending, decidedBy: nil, reason: nil,
            createdAt: Fixtures.ago(age), decidedAt: nil, ruleReason: "Claude asks you", question: prompt)
    }
}

@MainActor
struct QuestionCardModelTests {
    let sent = SentMessages()

    func makeModel(_ pending: [DecisionRecord], area: AppArea = .sessions) -> AppModel {
        let sent = sent
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.onSend = { message in
            switch message {
            case .watchTimeline, .unwatchTimeline: break
            default: sent.record(message)
            }
        }
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: pending)))
        model.show(area)
        if area == .sessions {
            model.select(session: QuestionUIFixtures.session)
            // A session opens on its composer; ⌘↩ moves the keyboard to its waiting card.
            model.jumpToApproval()
        }
        return model
    }

    @Test func theCardCarriesTheSanitizedQuestion() throws {
        let model = makeModel([QuestionUIFixtures.record(1, QuestionUIFixtures.restore)])
        let question = try #require(model.pendingCards.first?.question)
        #expect(question.title == "The gateway is off. Turn it back on?")
        #expect(question.answersOnClick)
        #expect(question.sections[0].options[0].recommended)
        #expect(question.sections[0].answer == nil)
        #expect(!model.canApprove(id: Fixtures.id(1)))
    }

    @Test func oneClickAnswersASingleChoiceQuestion() {
        let model = makeModel([QuestionUIFixtures.record(1, QuestionUIFixtures.restore)])
        model.pick(option: 1, section: 0, in: Fixtures.id(1))
        #expect(sent.all == [.answerQuestion(id: Fixtures.id(1), answers: [QuestionAnswer(selected: [1])])])
        #expect(model.pending.isEmpty)
        // The draft waits with the answer in flight (a lost answer brings the card back as it was).
        #expect(model.questionDrafts.keys.sorted() == [Fixtures.id(1)])
        // Once sent, nothing more goes out for it.
        model.pick(option: 0, section: 0, in: Fixtures.id(1))
        model.skipQuestion(id: Fixtures.id(1))
        #expect(sent.all.count == 1)
    }

    @Test func multipleChoiceTogglesThenSubmits() {
        let model = makeModel([QuestionUIFixtures.record(1, QuestionUIFixtures.targets)])
        let id = Fixtures.id(1)
        #expect(!model.canSubmitQuestion(id))
        model.pick(option: 0, section: 0, in: id)
        model.pick(option: 2, section: 0, in: id)
        model.pick(option: 2, section: 0, in: id)
        model.pick(option: 1, section: 0, in: id)
        #expect(model.questionDraft(for: id).picks == [[0, 1]])
        #expect(sent.all.isEmpty)
        #expect(model.canSubmitQuestion(id))
        model.submitQuestion(id: id)
        #expect(sent.all == [.answerQuestion(id: id, answers: [QuestionAnswer(selected: [0, 1])])])
    }

    @Test func severalQuestionsAreAnsweredWithOneSubmit() {
        let model = makeModel([QuestionUIFixtures.record(1, QuestionUIFixtures.plan)])
        let id = Fixtures.id(1)
        model.pick(option: 0, section: 0, in: id)
        #expect(model.questionDraft(for: id).active == 1)
        model.submitQuestion(id: id)
        #expect(sent.all.isEmpty)
        model.setOther("Analytics", section: 1, in: id)
        model.pick(option: 1, section: 1, in: id)
        model.submitQuestion(id: id)
        #expect(sent.all == [.answerQuestion(id: id, answers: [
            QuestionAnswer(selected: [0]), QuestionAnswer(selected: [1], other: "Analytics"),
        ])])
    }

    @Test func typingInASingleChoiceSectionReplacesItsPick() {
        let model = makeModel([QuestionUIFixtures.record(1, QuestionUIFixtures.plan)])
        let id = Fixtures.id(1)
        model.pick(option: 1, section: 0, in: id)
        model.setOther("MySQL", section: 0, in: id)
        #expect(model.questionDraft(for: id).picks[0].isEmpty)
        #expect(model.questionDraft(for: id).active == 0)
        model.setOther("  ", section: 0, in: id)
        model.pick(option: 0, section: 0, in: id)
        #expect(model.questionDraft(for: id).other[0] == "")
        // Out of range picks and fields do nothing.
        model.pick(option: 7, section: 0, in: id)
        model.pick(option: 0, section: 5, in: id)
        model.setOther("x", section: 5, in: id)
        model.pick(option: 0, section: 0, in: UUID())
        #expect(model.questionDraft(for: id).picks == [[0], []])
        #expect(model.questionDraft(for: UUID()).picks.isEmpty)
    }

    @Test func skipSendsNoAnswers() {
        let model = makeModel([QuestionUIFixtures.record(1, QuestionUIFixtures.plan)])
        model.skipQuestion(id: Fixtures.id(1))
        #expect(sent.all == [.answerQuestion(id: Fixtures.id(1), answers: nil)])
        model.skipQuestion(id: Fixtures.id(1))
        #expect(sent.all.count == 1)
    }

    @Test func nothingIsAnsweredOffline() {
        let model = makeModel([QuestionUIFixtures.record(1, QuestionUIFixtures.restore)])
        model.apply(.reconnecting(attempt: 1))
        #expect(!model.canAnswer)
        model.pick(option: 0, section: 0, in: Fixtures.id(1))
        model.skipQuestion(id: Fixtures.id(1))
        #expect(sent.all.isEmpty)
        #expect(model.pending.count == 1)
    }

    @Test func numberKeysPickInTheActiveSection() {
        let model = makeModel([QuestionUIFixtures.record(1, QuestionUIFixtures.plan)])
        #expect(model.handle(KeyInput(key: "2", modifiers: [])))
        #expect(model.questionDraft(for: Fixtures.id(1)).picks == [[1], []])
        #expect(model.handle(KeyInput(key: "3", modifiers: [])))
        #expect(model.handle(KeyInput(key: "1", modifiers: [])))
        #expect(model.questionDraft(for: Fixtures.id(1)).picks == [[1], [0, 2]])
        // Not 0, 5 or ⌘1 (an area switch); and letters keep their meaning.
        #expect(!model.handleQuestionKey(KeyInput(key: "5", modifiers: [])))
        #expect(!model.handleQuestionKey(KeyInput(key: "0", modifiers: [])))
        #expect(!model.handleQuestionKey(KeyInput(key: "1", modifiers: .command)))
        #expect(!model.handleQuestionKey(KeyInput(key: "x", modifiers: [])))
        #expect(sent.all.isEmpty)
    }

    @Test func numberKeysTypeWhileOtherHasTheKeyboard() {
        let model = makeModel([QuestionUIFixtures.record(1, QuestionUIFixtures.plan)])
        model.setEditing(.questionOther, true)
        #expect(model.isTextInputFocused)
        #expect(!model.rootTakesKeyboard)
        #expect(!model.handle(KeyInput(key: "1", modifiers: [])))
        #expect(model.questionDraft(for: Fixtures.id(1)).picks == [[], []])
        // Escape leaves the field without skipping.
        #expect(model.handle(KeyInput(key: KeyEquivalent.escape.character, modifiers: [])))
        #expect(!model.isTextInputFocused)
        #expect(sent.all.isEmpty)
    }

    @Test func escapeSkipsTheFocusedQuestion() {
        let model = makeModel([QuestionUIFixtures.record(1, QuestionUIFixtures.restore)])
        #expect(model.handle(KeyInput(key: KeyEquivalent.escape.character, modifiers: [])))
        #expect(sent.all == [.answerQuestion(id: Fixtures.id(1), answers: nil)])
    }

    @Test func approveDenyAndReplyLeaveAQuestionAlone() {
        let model = makeModel([QuestionUIFixtures.record(1, QuestionUIFixtures.restore)], area: .inbox)
        model.select(decision: Fixtures.id(1))
        #expect(model.focusedQuestionCard?.id == Fixtures.id(1))
        _ = model.perform(.approvalAllow)
        _ = model.perform(.approvalDeny)
        _ = model.perform(.reply)
        #expect(!model.isReplying)
        model.decide(id: Fixtures.id(1), verdict: .allow)
        #expect(sent.all.isEmpty)
        #expect(model.pending.count == 1)
        // The number keys work on the inbox's selected question too.
        #expect(model.handle(KeyInput(key: "1", modifiers: [])))
        #expect(sent.all == [.answerQuestion(id: Fixtures.id(1), answers: [QuestionAnswer(selected: [0])])])
    }

    @Test func draftsOfQuestionsThatLeftAreForgotten() {
        let model = makeModel([QuestionUIFixtures.record(1, QuestionUIFixtures.plan)])
        model.pick(option: 0, section: 0, in: Fixtures.id(1))
        #expect(model.questionDrafts.count == 1)
        model.apply(.event(seq: 2, .decisionResolved(Fixtures.resolved(QuestionUIFixtures.record(1, nil), .denied))))
        #expect(model.questionDrafts.isEmpty)
        #expect(model.focusedQuestionCard == nil)
        #expect(!model.skipFocusedQuestion())
    }

    @Test func theViewsActionsAnswer() {
        let model = makeModel([QuestionUIFixtures.record(1, QuestionUIFixtures.plan)])
        let card = model.pendingCards[0]
        let question = card.question!
        let view = QuestionCardView(model: model, card: card, question: question)
        view.select()
        #expect(model.selection.decisionId == card.id)
        QuestionOptionButton(model: model, cardId: card.id, section: 0, option: 1, item: question.sections[0].options[1],
                             multiSelect: false, isPicked: false, showsKey: true).tap()
        let other = QuestionOtherField(model: model, cardId: card.id, section: 1)
        other.text.wrappedValue = "Search"
        #expect(other.read() == "Search")
        other.reportFocus()
        other.endEditing()
        other.submit()
        #expect(sent.all == [.answerQuestion(id: card.id, answers: [
            QuestionAnswer(selected: [1]), QuestionAnswer(selected: [], other: "Search"),
        ])])
        view.submit()
        view.skip()
        #expect(sent.all.count == 1)
        #expect(QuestionOtherField(model: model, cardId: card.id, section: 9).read() == "")
    }

    @Test func labelsForAssistiveTechnology() {
        #expect(QuestionCardView.accessibilityLabel(for: QuestionCardModel(QuestionUIFixtures.restore), agent: .claude)
            == "Claude asks: The gateway is off. Turn it back on?")
        #expect(QuestionCardView.waitingText(since: Fixtures.ago(40), now: Fixtures.now, agent: .claude) == "Claude asks · 40s")
        #expect(QuestionCardView.waitingText(since: Fixtures.ago(40), now: Fixtures.now, agent: .codex) == "Codex asks · 40s")
        #expect(QuestionCardView.accessibilityLabel(for: QuestionCardModel(QuestionUIFixtures.restore), agent: .unknown)
            == "The agent asks: The gateway is off. Turn it back on?")
        let option = QuestionCardModel(QuestionUIFixtures.restore).sections[0].options[0]
        #expect(QuestionOptionButton.accessibilityLabel(option, picked: true)
            == "Turn gateway back on now, recommended, selected")
        #expect(QuestionCardModel(QuestionPrompt(items: [])).title == "")
    }

    @Test func theMenuBarSendsQuestionsToTheWindow() {
        let model = makeModel([QuestionUIFixtures.record(1, QuestionUIFixtures.restore)], area: .inbox)
        var opened = 0
        MenuBarRow(model: model, card: model.pendingCards[0], onOpen: { opened += 1 }).open()
        #expect(opened == 1)
        #expect(model.selection.decisionId == Fixtures.id(1))
    }
}

@MainActor
struct QuestionExchangeTests {
    func call(_ prompt: QuestionPrompt, status: ToolCall.Status) -> ToolCallRow {
        ToolCallRow(ToolCall(toolUseId: "toolu_q", name: "AskUserQuestion", summary: "s", status: status, question: prompt))
    }

    @Test func theAnswerLineSaysWhereTheQuestionStands() throws {
        let answered = QuestionUIFixtures.plan.answered([QuestionAnswer(selected: [0]), QuestionAnswer(selected: [], other: "SSO")])
        let sections = try #require(call(answered, status: .succeeded).question).sections
        #expect(QuestionExchangeView.answerLine(sections[0], status: .succeeded) == "→ Postgres")
        #expect(QuestionExchangeView.answerLine(sections[1], status: .succeeded) == "→ SSO")
        let open = try #require(call(QuestionUIFixtures.plan, status: .running).question).sections[0]
        #expect(QuestionExchangeView.answerLine(open, status: .running) == "Waiting for your answer")
        #expect(QuestionExchangeView.answerLine(open, status: .failed) == "Skipped")
        #expect(QuestionExchangeView.answerLine(open, status: .succeeded) == "No answer")
        #expect(QuestionExchangeView.caption(open, agentName: "Claude") == "Claude asked · DATABASE")
        let bare = QuestionCardModel(QuestionPrompt(items: [QuestionItem(question: "Q", header: "", options: [], multiSelect: false)]))
        #expect(QuestionExchangeView.caption(bare.sections[0], agentName: "Codex") == "Codex asked")
        #expect(QuestionExchangeView.accessibilityLabel(bare, status: .failed, agentName: "Codex") == "Codex asked: Q. Skipped")
    }

    @Test func aQuestionStandsAloneInTheConversation() {
        let store = TimelineStore(sessionId: "s")
        let tool = { (id: String, question: QuestionPrompt?) in
            TimelineItem(id: id, at: Fixtures.now, kind: .toolCall(ToolCall(
                toolUseId: id, name: question == nil ? "Bash" : "AskUserQuestion", summary: id, status: .running,
                question: question)))
        }
        store.replaceAll([
            tool("a", nil), tool("q", QuestionUIFixtures.restore), tool("b", nil), tool("c", nil),
            tool("q2", QuestionUIFixtures.targets),
        ])
        let shapes = store.rows.map { row -> [String] in
            guard case .tools(_, let calls) = row else { return [] }
            return calls.map(\.id)
        }
        #expect(shapes == [["a"], ["q"], ["b", "c"], ["q2"]])
        // The answered call replaces the asked one in place.
        store.merge([TimelineItem(id: "q", at: Fixtures.now, kind: .toolCall(ToolCall(
            toolUseId: "q", name: "AskUserQuestion", summary: "q", status: .succeeded,
            question: QuestionUIFixtures.restore.answered([QuestionAnswer(selected: [0])]))))])
        guard case .tools(_, let calls) = store.rows[1] else {
            Issue.record("not a strip")
            return
        }
        #expect(calls[0].question?.sections[0].answer == "Turn gateway back on now")
    }
}

@MainActor
struct QuestionSnapshotTests {
    func model(_ pending: [DecisionRecord], connection: ConnectionState = .connected) -> AppModel {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.apply(connection)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: pending)))
        model.show(.sessions)
        model.select(session: QuestionUIFixtures.session)
        return model
    }

    func stack(_ model: AppModel) -> some View {
        Canvas(alignment: .topLeading) {
            InlineApprovals(model: model, sessionId: QuestionUIFixtures.session)
        }
    }

    @Test func singleChoice() {
        let model = model([QuestionUIFixtures.record(1, QuestionUIFixtures.restore)])
        assertAppearances(of: stack(model), size: CGSize(width: 760, height: 420), named: "question-single")
    }

    @Test func multipleChoicePicked() {
        let model = model([QuestionUIFixtures.record(1, QuestionUIFixtures.targets),
                           Fixtures.decision(2, session: QuestionUIFixtures.session, headline: "Run the tests",
                                             detail: "npm test", age: 10)])
        model.pick(option: 0, section: 0, in: Fixtures.id(1))
        model.pick(option: 2, section: 0, in: Fixtures.id(1))
        assertAppearances(of: stack(model), size: CGSize(width: 760, height: 440), named: "question-multi")
    }

    @Test func severalQuestionsOffline() {
        let model = model([QuestionUIFixtures.record(1, QuestionUIFixtures.plan)], connection: .failed("down"))
        assertAppearances(of: stack(model), size: CGSize(width: 760, height: 560), named: "question-several")
    }

    @Test func inTheInbox() {
        let model = model([QuestionUIFixtures.record(1, QuestionUIFixtures.restore)])
        model.show(.inbox)
        model.setOther("Turn it on at 6pm", section: 0, in: Fixtures.id(1))
        assertAppearances(of: InboxView(model: model), size: CGSize(width: 820, height: 520), named: "question-inbox")
    }

    @Test func inTheMenuBar() {
        let model = model([QuestionUIFixtures.record(1, QuestionUIFixtures.restore)])
        assertAppearances(
            of: Canvas { MenuBarRow(model: model, card: model.pendingCards[0], onOpen: {}) },
            size: CGSize(width: 380, height: 160), named: "question-menubar")
    }

    @Test func theExchangeWaitingForAnAnswer() {
        let row = TimelineRow.tools(id: "q", calls: [ToolCallRow(ToolCall(
            toolUseId: "q", name: "AskUserQuestion", summary: "s", status: .running, question: QuestionUIFixtures.restore))])
        assertAppearances(
            of: Canvas { TimelineRowView(row: row) }, size: CGSize(width: 880, height: 160),
            named: "question-exchange-waiting")
    }

    @Test func theExchangeInTheConversation() {
        let answered = QuestionUIFixtures.plan.answered([QuestionAnswer(selected: [0]), QuestionAnswer(selected: [0, 2])])
        let row = TimelineRow.tools(id: "q", calls: [ToolCallRow(ToolCall(
            toolUseId: "q", name: "AskUserQuestion", summary: "s", status: .succeeded, question: answered))])
        assertAppearances(
            of: Canvas { TimelineRowView(row: row) }, size: CGSize(width: 880, height: 240), named: "question-exchange")
    }
}
