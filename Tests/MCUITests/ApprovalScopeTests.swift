import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// U4: "this time" / "for this session", the card resolving at once, the decision keys'
/// intents, and secret answers.
@MainActor
struct ApprovalScopeTests {
    let sent = SentMessages()

    func card(_ model: AppModel) -> DecisionCardModel {
        model.sessionDecisions(for: ApprovalCardFixtures.session)[0]
    }

    // MARK: Scope

    @Test func theScopeIsOfferedOnlyWhereTheAgentOfferedIt() {
        let model = ApprovalCardFixtures.model([ApprovalCardFixtures.scoped(1), ApprovalCardFixtures.scoped(2, offers: false)], sent: sent)
        #expect(model.offersSessionScope(Fixtures.id(1)))
        #expect(!model.offersSessionScope(Fixtures.id(2)))
        #expect(!model.offersSessionScope(UUID()))
    }

    @Test func forThisSessionSendsTheSessionScope() {
        let model = ApprovalCardFixtures.model([ApprovalCardFixtures.scoped(1)], sent: sent)
        InlineApprovalCard(model: model, card: card(model), position: nil, isReplying: false).approveForSession()
        #expect(sent.all == [.decide(id: Fixtures.id(1), verdict: .allow, message: nil, scope: .session)])
    }

    @Test func theInboxCardSendsItToo() {
        let model = ApprovalCardFixtures.model([ApprovalCardFixtures.scoped(1)], sent: sent, area: .inbox)
        let card = model.pendingCards.first { $0.id == Fixtures.id(1) }!
        DecisionCard(model: model, card: card, isSelected: true, isReplying: false, canDecide: true).approveForSession()
        #expect(sent.all == [.decide(id: Fixtures.id(1), verdict: .allow, message: nil, scope: .session)])
        #expect(DecisionCard.reviewTitle == "Review in session")
    }

    @Test func theSessionScopeIsNeverSentWhereItWasNotOffered() {
        let model = ApprovalCardFixtures.model([ApprovalCardFixtures.scoped(1, offers: false)], sent: sent)
        model.approveForSession(id: Fixtures.id(1))
        model.decide(id: Fixtures.id(1), verdict: .allow, scope: .session)
        #expect(sent.all.isEmpty)
        // The narrowest scope is always fine.
        model.decide(id: Fixtures.id(1), verdict: .allow, scope: .once)
        #expect(sent.all == [.decide(id: Fixtures.id(1), verdict: .allow, message: nil, scope: .once)])
    }

    @Test func aDenyCarriesNoScope() {
        let model = ApprovalCardFixtures.model([ApprovalCardFixtures.scoped(1)], sent: sent)
        model.decide(id: Fixtures.id(1), verdict: .deny, scope: .session, switchMode: .acceptEdits)
        #expect(sent.all == [.decide(id: Fixtures.id(1), verdict: .deny, message: nil)])
    }

    @Test func theScopeControlsActions() {
        var calls: [String] = []
        let control = ScopeControl(approveOnce: { calls.append("once") }, approveForSession: { calls.append("session") })
        control.approveOnce()
        control.approveForSession()
        #expect(calls == ["once", "session"])
        #expect(ScopeControl.onceIntent.key == "y")
        #expect(ScopeControl.sessionIntent.key == "a")
    }

    // MARK: Keys

    @Test func eachIntentHasItsKey() {
        #expect(ApprovalIntent.allCases.map(\.key) == ["y", "n", "a"])
    }

    @Test func aForTheSessionKeyNeverFallsBackToAPlainAllow() {
        let model = ApprovalCardFixtures.model([ApprovalCardFixtures.scoped(1, offers: false)], sent: sent)
        #expect(!model.performApproval(.allowForSession))
        #expect(sent.all.isEmpty)
        #expect(model.performApproval(.allow))
        #expect(sent.all == [.decide(id: Fixtures.id(1), verdict: .allow, message: nil)])
    }

    @Test func theSessionKeyAllowsForTheSessionWhereOffered() {
        let model = ApprovalCardFixtures.model([ApprovalCardFixtures.scoped(1)], sent: sent)
        #expect(model.performApproval(.allowForSession))
        #expect(sent.all == [.decide(id: Fixtures.id(1), verdict: .allow, message: nil, scope: .session)])
    }

    @Test func theKeysRespectTheFullDetailRule() {
        let model = ApprovalCardFixtures.model([SessionApprovalFixtures.long(30)], sent: sent)
        #expect(!model.performApproval(.allow))
        #expect(!model.performApproval(.allowForSession))
        #expect(model.performApproval(.deny))
        #expect(model.isReplying)
        #expect(sent.all.isEmpty)
    }

    @Test func noKeysForAQuestionOrWithoutACard() {
        let question = ApprovalCardFixtures.model([QuestionUIFixtures.record(1, QuestionUIFixtures.restore)], sent: sent)
        let none = ApprovalCardFixtures.model([], sent: sent)
        for intent in ApprovalIntent.allCases {
            #expect(!question.performApproval(intent))
            #expect(!none.performApproval(intent))
        }
        #expect(sent.all.isEmpty)
    }

    // MARK: Resolving

    @Test func decidingResolvesTheCardInTheSameUpdateThatSendsIt() {
        let model = ApprovalCardFixtures.model([ApprovalCardFixtures.scoped(1)], sent: sent)
        var seen: (resolving: Bool, shown: Bool)?
        model.onSend = { message in
            guard case .decide = message else { return }
            seen = (model.isResolving(Fixtures.id(1)), model.pendingCards.contains { $0.id == Fixtures.id(1) })
        }
        #expect(!model.isResolving(Fixtures.id(1)))
        model.approveForSession(id: Fixtures.id(1))
        #expect(seen?.resolving == true)
        #expect(seen?.shown == false)
    }

    @Test func aReplyThatItIsStillPendingRestoresTheCard() {
        let record = ApprovalCardFixtures.scoped(1)
        let model = ApprovalCardFixtures.model([record], sent: sent)
        model.approveForSession(id: record.id)
        #expect(model.sessionDecisions(for: ApprovalCardFixtures.session).isEmpty)
        model.apply(.event(seq: 2, .decisionResolved(record)))
        #expect(!model.isResolving(record.id))
        #expect(model.sessionDecisions(for: ApprovalCardFixtures.session).map(\.id) == [record.id])
    }

    @Test func offlineOnlyPlainVerdictsWait() {
        let model = ApprovalCardFixtures.model([ApprovalCardFixtures.scoped(1), ApprovalCardFixtures.scoped(2)], sent: sent)
        model.apply(.reconnecting(attempt: 1))
        model.approveForSession(id: Fixtures.id(1))
        #expect(model.queuedActions.isEmpty)
        #expect(model.toast?.message == AppModel.reconnectToApproveMessage)
        #expect(model.pending.contains { $0.id == Fixtures.id(1) })
        model.decide(id: Fixtures.id(2), verdict: .allow)
        #expect(model.queuedActions.count == 1)
        #expect(sent.all.isEmpty)
    }

    @Test func offlineAPlanIsSentBackButNeverApprovedLater() {
        let model = ApprovalCardFixtures.model([ApprovalCardFixtures.plan(1), ApprovalCardFixtures.plan(2)], sent: sent)
        model.notePlanShown(id: Fixtures.id(1))
        model.apply(.reconnecting(attempt: 1))
        model.approvePlan(id: Fixtures.id(1), acceptingEdits: false)
        #expect(model.queuedActions.isEmpty)
        #expect(model.toast?.message == AppModel.reconnectToApproveMessage)
        model.decide(id: Fixtures.id(2), verdict: .deny, message: "not yet")
        #expect(model.queuedActions.count == 1)
        #expect(PlanApprovalCard.offlineNote == "reconnecting · approve once connected")
        #expect(FormCard.offlineNote == "reconnecting · submit once connected")
        #expect(ScopeControl.offlineNote.contains("for this session"))
    }

    // MARK: A lost verdict

    /// Sends a verdict, loses the link, and brings back a snapshot listing `pending`.
    func lose(_ model: AppModel, pending: [DecisionRecord]) {
        model.apply(.reconnecting(attempt: 1))
        model.apply(.connected)
        model.apply(.event(seq: 9, .snapshot(sessions: Fixtures.sessions, pending: pending)))
    }

    @Test func aLostFormIsNeverResentAndComesBackFilledIn() {
        let record = ApprovalCardFixtures.form(1)
        let model = ApprovalCardFixtures.model([record], sent: sent)
        model.updateForm(id: record.id) { $0.setting("name", text: "x") }
        model.submitForm(id: record.id)
        #expect(sent.all.count == 1)
        lose(model, pending: [record])
        #expect(sent.all.count == 1)
        #expect(model.toast?.message.contains("couldn’t send") == true)
        #expect(model.pending.map(\.id) == [record.id])
        #expect(model.formCard(for: record.id)?.text("name") == "x")
    }

    @Test func aLostSessionScopeIsNeverResentWithout() {
        let record = ApprovalCardFixtures.scoped(1)
        let model = ApprovalCardFixtures.model([record], sent: sent)
        model.approveForSession(id: record.id)
        lose(model, pending: [record])
        #expect(sent.all == [.decide(id: record.id, verdict: .allow, message: nil, scope: .session)])
        #expect(model.pending.map(\.id) == [record.id])
    }

    @Test func aLostModeSwitchIsNeverResentWithout() {
        let record = ApprovalCardFixtures.plan(1)
        let model = ApprovalCardFixtures.model([record], sent: sent)
        model.notePlanShown(id: record.id)
        model.approvePlan(id: record.id, acceptingEdits: true)
        lose(model, pending: [record])
        #expect(sent.all.count == 1)
        #expect(model.pending.map(\.id) == [record.id])
    }

    @Test func aLostPlainVerdictIsResentOnlyForTheSameRecord() {
        let record = ApprovalCardFixtures.scoped(1, offers: false)
        let model = ApprovalCardFixtures.model([record], sent: sent)
        model.decide(id: record.id, verdict: .allow)
        lose(model, pending: [record])
        #expect(sent.all == Array(repeating: .decide(id: record.id, verdict: .allow, message: nil), count: 2))

        let other = Fixtures.decision(2, session: ApprovalCardFixtures.session, headline: "Bash: ls", detail: "ls", age: 5)
        let changed = Fixtures.decision(2, session: ApprovalCardFixtures.session, headline: "Bash: rm", detail: "rm -rf ~", age: 5)
        let second = SentMessages()
        let model2 = ApprovalCardFixtures.model([other], sent: second)
        model2.decide(id: other.id, verdict: .allow)
        lose(model2, pending: [changed])
        #expect(second.all.count == 1)
        #expect(model2.pending.map(\.id) == [other.id])
        #expect(model2.toast?.message.contains("couldn’t send") == true)
    }

    @Test func aLostAnswerToAQuestionIsNeverResentAsAVerdict() {
        let record = QuestionUIFixtures.record(1, QuestionUIFixtures.restore)
        let model = ApprovalCardFixtures.model([record], sent: sent)
        model.pick(option: 0, section: 0, in: record.id)
        lose(model, pending: [record])
        #expect(sent.all.count == 1)
        #expect(model.pending.map(\.id) == [record.id])
    }

    @Test func aLostQuestionComesBackWithItsAnswersAndAPlanWithItsNote() {
        let question = QuestionUIFixtures.record(1, QuestionUIFixtures.targets)
        let model = ApprovalCardFixtures.model([question], sent: sent)
        model.pick(option: 1, section: 0, in: question.id)
        model.submitQuestion(id: question.id)
        lose(model, pending: [question])
        #expect(model.questionDraft(for: question.id).picks == [[1]])

        let plan = ApprovalCardFixtures.plan(2)
        let second = SentMessages()
        let planModel = ApprovalCardFixtures.model([plan], sent: second)
        planModel.beginReply()
        planModel.replyDraft = "Split step 2"
        planModel.submitReply()
        #expect(!planModel.isReplying)
        lose(planModel, pending: [plan])
        #expect(second.all.count == 1)
        #expect(planModel.isReplying)
        #expect(planModel.replyDraft == "Split step 2")
        #expect(planModel.selection.decisionId == plan.id)
    }

    @Test func aQueuedDenyOnAPlanIsNeverResent() {
        let plan = ApprovalCardFixtures.plan(1)
        let model = ApprovalCardFixtures.model([plan], sent: sent)
        model.apply(.reconnecting(attempt: 1))
        model.decide(id: plan.id, verdict: .deny, message: "not yet")
        model.apply(.connected)
        model.apply(.event(seq: 9, .snapshot(sessions: Fixtures.sessions, pending: [plan])))
        #expect(model.inFlight[plan.id]?.resendable == false)
        #expect(sent.all == [.decide(id: plan.id, verdict: .deny, message: "not yet")])
    }

    @Test func aQueuedVerdictOnAChangedRecordIsNotSent() {
        let record = Fixtures.decision(2, session: ApprovalCardFixtures.session, headline: "Bash: ls", detail: "ls", age: 5)
        let changed = Fixtures.decision(2, session: ApprovalCardFixtures.session, headline: "Bash: rm", detail: "rm -rf ~", age: 5)
        let model = ApprovalCardFixtures.model([record], sent: sent)
        model.apply(.reconnecting(attempt: 1))
        model.decide(id: record.id, verdict: .allow)
        #expect(model.queuedActions.count == 1)
        model.apply(.connected)
        model.apply(.event(seq: 9, .snapshot(sessions: Fixtures.sessions, pending: [changed])))
        #expect(sent.all.isEmpty)
        #expect(model.queuedActions.isEmpty)
        #expect(model.pending.map(\.detail) == ["rm -rf ~"])
        #expect(model.toast?.message.contains("couldn’t send") == true)
    }

    @Test func aSnapshotListingADecisionTwiceIsReadByItsFirstRecord() {
        let record = Fixtures.decision(2, session: ApprovalCardFixtures.session, headline: "Bash: ls", detail: "ls", age: 5)
        let changed = Fixtures.decision(2, session: ApprovalCardFixtures.session, headline: "Bash: rm", detail: "rm -rf ~", age: 5)
        let model = ApprovalCardFixtures.model([record], sent: sent)
        model.apply(.reconnecting(attempt: 1))
        model.decide(id: record.id, verdict: .allow)
        model.apply(.connected)
        // The first record the host lists is the one the verdict is checked against.
        model.apply(.event(seq: 9, .snapshot(sessions: Fixtures.sessions, pending: [changed, record])))
        #expect(sent.all.isEmpty)
        #expect(model.queuedActions.isEmpty)
        #expect(model.toast?.message.contains("couldn’t send") == true)
    }

    @Test func aRefusedSendKeepsTheReplyAndTheSelection() {
        let model = ApprovalCardFixtures.model([ApprovalCardFixtures.scoped(1)], sent: sent)
        model.beginReply()
        model.replyDraft = "half typed"
        model.apply(.reconnecting(attempt: 1))
        model.approveForSession(id: Fixtures.id(1))
        #expect(model.replyDraft == "half typed")
        #expect(model.isReplying)
        #expect(model.selection.decisionId == Fixtures.id(1))
    }

    @Test func aCardsFocusRequestIsWithdrawnWhenTheUserMovesOrTypes() {
        let model = ApprovalCardFixtures.model([ApprovalCardFixtures.form(1)], sent: sent)
        model.focusCard(id: Fixtures.id(1))
        model.setEditing(.search, true)
        #expect(model.cardFocusRequest == nil)
        model.setEditing(.search, false)
        model.focusCard(id: Fixtures.id(1))
        model.show(.inbox)
        #expect(model.cardFocusRequest == nil)
        model.show(.sessions)
        model.focusCard(id: Fixtures.id(1))
        model.isComposerFocused = true
        #expect(model.cardFocusRequest == nil)
    }

    // MARK: Authentication

    @Test func aSignedApprovalKeepsItsScope() async {
        let signer = FakePresenceSigner()
        let model = ApprovalCardFixtures.model([ApprovalCardFixtures.scoped(1)], sent: sent)
        model.presenceSigner = signer
        model.approveForSession(id: Fixtures.id(1))
        #expect(await until { !sent.all.isEmpty })
        guard case .decide(let id, .allow, nil, let proof?, .session?, nil, nil) = sent.all.first else {
            Issue.record("not a signed session-wide allow: \(sent.all)")
            return
        }
        #expect(id == Fixtures.id(1))
        #expect(!proof.signature.isEmpty)
        // The proof is for the allow as sent: "for this session", never the plain one.
        let record = ApprovalCardFixtures.scoped(1)
        #expect(signer.signed == [.approve(record, scope: .session)])
        #expect(signer.signed != [.approve(record)])
    }

    /// "For this session" is always signed when this Mac has an approval key, even for a
    /// request the rules merely do not cover: the host takes it from a laptop only with a
    /// proof. The same request approved once is sent as it is.
    @Test func approvingForTheSessionIsSignedEvenWhenTheRequestIsNotDangerous() async {
        let base = ApprovalCardFixtures.scoped(1)
        let ordinary = DecisionRecord(
            id: base.id, sessionId: base.sessionId, requestId: base.requestId, toolName: base.toolName, headline: base.headline,
            detail: base.detail, status: .pending, decidedBy: nil, reason: nil, createdAt: base.createdAt, decidedAt: nil,
            ruleReason: "not covered by rules", offersSessionScope: true, notes: ["for the session: Bash(npm test:*)"])
        let signer = FakePresenceSigner()
        let model = ApprovalCardFixtures.model([ordinary], sent: sent)
        model.presenceSigner = signer
        #expect(!model.signsApproval(of: ordinary) && model.signsApproval(of: ordinary, scope: .session))
        model.approveForSession(id: ordinary.id)
        #expect(await until { !sent.all.isEmpty })
        #expect(signer.signed == [.approve(ordinary, scope: .session)])
        guard case .decide(_, .allow, nil, _?, .session?, nil, nil) = sent.all.first else {
            Issue.record("not a signed session-wide allow: \(sent.all)")
            return
        }
        // Without a key nothing is signed, and nothing claims to be.
        signer.hasKey = false
        #expect(!model.signsApproval(of: ordinary, scope: .session))
    }

    @Test func aSignedPlanApprovalBindsItsModeSwitch() async {
        let signer = FakePresenceSigner()
        let model = ApprovalCardFixtures.model([ApprovalCardFixtures.plan(1)], sent: sent)
        model.presenceSigner = signer
        model.notePlanShown(id: Fixtures.id(1))
        model.approvePlan(id: Fixtures.id(1), acceptingEdits: true)
        #expect(await until { !sent.all.isEmpty })
        #expect(signer.signed == [.approve(ApprovalCardFixtures.plan(1), switchMode: .acceptEdits)])
    }

    @Test func aGatedApprovalKeepsItsModeSwitch() async {
        let gate = PassingGate()
        let model = ApprovalCardFixtures.model([ApprovalCardFixtures.plan(1)], sent: sent)
        model.approvalGate = gate
        model.notePlanShown(id: Fixtures.id(1))
        model.approvePlan(id: Fixtures.id(1), acceptingEdits: true)
        #expect(await until { !sent.all.isEmpty })
        #expect(gate.asked == [Fixtures.id(1)])
        #expect(sent.all == [.decide(id: Fixtures.id(1), verdict: .allow, message: nil, switchMode: .acceptEdits)])
    }

    // MARK: Secrets

    @Test func aSecretQuestionUsesASecureFieldAndHidesItsAnswer() throws {
        let model = ApprovalCardFixtures.model([ApprovalCardFixtures.secretQuestion(1)], sent: sent)
        let question = try #require(card(model).question)
        #expect(question.sections[0].secret)
        #expect(!QuestionCardModel(QuestionUIFixtures.restore).sections[0].secret)
        let field = QuestionOtherField(model: model, cardId: Fixtures.id(1), section: 0, secret: question.sections[0].secret)
        field.text.wrappedValue = "tok-123"
        #expect(field.read() == "tok-123")
        #expect(model.questionDraft(for: Fixtures.id(1)).other == ["tok-123"])
        #expect(!"\(model.questionDraft(for: Fixtures.id(1)))".contains("tok-123"))
        #expect(QuestionOtherField.secretPlaceholder == "Secret answer…")
        let answered = QuestionCardModel(ApprovalCardFixtures.secretPrompt.answered([QuestionAnswer(selected: [], other: "tok-123")]))
        #expect(answered.sections[0].answer == QuestionCardModel.secretAnswer)
    }

    @Test func aSecretNeverAppearsInTheModelsDescription() {
        let secret = "ghp_s3cretTokenValue"
        let model = ApprovalCardFixtures.model([ApprovalCardFixtures.secretQuestion(1)], sent: sent)
        model.setOther(secret, section: 0, in: Fixtures.id(1))
        #expect(model.questionDraft(for: Fixtures.id(1)).other == [secret])
        var dumped = ""
        dump(model, to: &dumped)
        #expect(!dumped.isEmpty)
        #expect(!dumped.contains(secret))
        let draft = model.questionDraft(for: Fixtures.id(1))
        for text in [String(describing: model), String(reflecting: model), "\(draft)", String(reflecting: draft),
                     String(describing: model.questionDrafts)] {
            #expect(!text.contains(secret))
        }
        #expect("\(draft)" == "QuestionDraft(picks: [[]], other: [\"typed\"], active: 0)")
        #expect("\(QuestionDraft(sections: 1))".contains("\"empty\""))
        // It still goes to the agent, once, when submitted.
        model.submitQuestion(id: Fixtures.id(1))
        #expect(sent.all == [.answerQuestion(id: Fixtures.id(1), answers: [QuestionAnswer(selected: [], other: secret)])])
    }
}

/// Asks nobody and lets every approval through; records what it was asked about.
@MainActor
final class PassingGate: ApprovalGate {
    private(set) var asked: [UUID] = []

    func needsAuthentication(for record: DecisionRecord) -> Bool { true }

    func authorize(_ record: DecisionRecord) async -> Bool {
        asked.append(record.id)
        return true
    }
}
