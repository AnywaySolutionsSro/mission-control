import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// U4: plan, form and scoped approvals, for the model and snapshot tests.
enum ApprovalCardFixtures {
    static let session = "s-7f3a"

    static let planText = """
        ## Add a retry to the uploader

        1. Wrap `upload()` in a retry with **exponential** backoff
        2. Add tests for three failures in a row
        3. Log each retry once

        See https://example.com/retry first.
        """

    static func plan(_ n: Int, _ text: String = planText, hostCut: Bool = false, age: TimeInterval = 40) -> DecisionRecord {
        DecisionRecord(
            id: Fixtures.id(n), sessionId: session, requestId: "r-\(n)", toolName: "ExitPlanMode",
            headline: "Ready to code? Here is the plan", detail: "plan", status: .pending, decidedBy: nil, reason: nil,
            createdAt: Fixtures.ago(age), decidedAt: nil, ruleReason: "The agent finished planning",
            detailTruncated: hostCut, plan: text)
    }

    static let prompt = FormPrompt(
        message: "GitHub needs a few details to create the repository",
        fields: [
            FormField(key: "name", label: "Repository name", kind: .text, required: true),
            FormField(key: "ok", label: "Create it as private", kind: .boolean, required: false),
        ],
        url: nil)

    static let richPrompt = FormPrompt(
        message: "Set up the deploy",
        fields: [
            FormField(key: "region", label: "Region", kind: .choice(["eu-west-1", "us-east-1"]), required: true),
            FormField(key: "replicas", label: "Replicas", kind: .number, required: false),
            FormField(key: "notes", label: "", kind: .text, required: false),
        ],
        url: "https://example.com/authorize?client=octopod")

    static func form(_ n: Int, _ prompt: FormPrompt = prompt, hostCut: Bool = false) -> DecisionRecord {
        DecisionRecord(
            id: Fixtures.id(n), sessionId: session, requestId: "r-\(n)", toolName: "mcp__github",
            headline: "GitHub asks for details", detail: "elicitation", status: .pending, decidedBy: nil, reason: nil,
            createdAt: Fixtures.ago(30), decidedAt: nil, detailTruncated: hostCut, form: prompt)
    }

    static func scoped(_ n: Int, offers: Bool = true) -> DecisionRecord {
        DecisionRecord(
            id: Fixtures.id(n), sessionId: session, requestId: "r-\(n)", toolName: "Bash",
            headline: "Bash: npm test", detail: "npm test", status: .pending, decidedBy: nil, reason: nil,
            createdAt: Fixtures.ago(25), decidedAt: nil, offersSessionScope: offers)
    }

    static let secretPrompt = QuestionPrompt(items: [
        QuestionItem(
            question: "Paste the deploy token for staging", header: "Token", options: [], multiSelect: false,
            secret: true, id: "token"),
    ])

    static func secretQuestion(_ n: Int) -> DecisionRecord {
        QuestionUIFixtures.record(n, secretPrompt)
    }

    @MainActor
    static func model(_ pending: [DecisionRecord], sent: SentMessages, area: AppArea = .sessions) -> AppModel {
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
            model.select(session: session)
            // A session opens on its composer; ⌘↩ moves the keyboard to its waiting card.
            model.jumpToApproval()
        }
        return model
    }
}

@MainActor
struct PlanApprovalTests {
    let sent = SentMessages()

    func card(_ model: AppModel) -> PlanApprovalCard {
        let card = model.sessionDecisions(for: ApprovalCardFixtures.session)[0]
        return PlanApprovalCard(model: model, card: card, plan: model.planCard(for: card.id)!)
    }

    @Test func aPlanRecordGetsAPlanCardAndNothingElse() {
        let model = ApprovalCardFixtures.model([ApprovalCardFixtures.plan(1), ApprovalCardFixtures.scoped(2)], sent: sent)
        #expect(model.planCard(for: Fixtures.id(1)) != nil)
        #expect(model.formCard(for: Fixtures.id(1)) == nil)
        #expect(model.planCard(for: Fixtures.id(2)) == nil)
        #expect(model.planCard(for: UUID()) == nil)
        #expect(model.requiresTheCard(Fixtures.id(1)))
        #expect(!model.requiresTheCard(Fixtures.id(2)))
        #expect(!model.requiresTheCard(UUID()))
    }

    @Test func thePlanIsRenderedWithEveryLinkInert() throws {
        let plan = PlanCardModel(ApprovalCardFixtures.planText)
        #expect(plan.rendersInFull)
        #expect(plan.blocks.count == 3)
        // The renderer would keep web links clickable; the plan card keeps none.
        let rendered = MarkdownRenderer.render(ApprovalCardFixtures.planText)
        let linked = rendered.compactMap(Self.text).flatMap { $0.runs.compactMap(\.link) }
        #expect(!linked.isEmpty)
        for text in plan.blocks.compactMap(Self.text) {
            #expect(text.runs.allSatisfy { $0.link == nil && $0.underlineStyle == nil })
        }
        let last = try #require(plan.blocks.last.flatMap(Self.text))
        #expect(String(last.characters).contains("https://example.com/retry"))
        // A titled link renders inert too, but it is not shown in full: its source must be opened.
        let titled = PlanCardModel("See [the notes](https://example.com/retry \"hidden\") first.")
        #expect(!titled.rendersInFull)
        #expect(titled.blocks.compactMap(Self.text).allSatisfy { $0.runs.allSatisfy { $0.link == nil } })
        // Every kind of block passes through; code and rules are left as they are.
        let all = PlanCardModel("# H\n\n- [a](https://a.example)\n\n> [q](https://q.example)\n\n```\nx\n```\n\n---")
        #expect(all.blocks.count == 5)
        #expect(all.blocks.compactMap(Self.text).allSatisfy { $0.runs.allSatisfy { $0.link == nil } })
    }

    static func text(_ block: MarkdownBlock) -> AttributedString? {
        switch block {
        case .paragraph(let text), .heading(_, let text), .quote(let text): text
        case .bulletList(let items), .numberedList(_, let items): items.reduce(AttributedString(), +)
        case .table(let table): table.header.map(\.text).reduce(AttributedString(), +)
        case .code, .rule: nil
        }
    }

    @Test func approveWaitsUntilTheWholePlanWasShown() {
        let model = ApprovalCardFixtures.model([ApprovalCardFixtures.plan(1)], sent: sent)
        let view = card(model)
        #expect(!model.canApprove(id: Fixtures.id(1)))
        view.approve()
        #expect(sent.all.isEmpty)
        // Mounted in a window that is not the key one, the plan has been shown to nobody.
        for state in [ControlActiveState.inactive, .active] {
            #expect(!PlanApprovalCard.isSeen(in: state))
            view.noteShown(in: state)
        }
        #expect(!model.canApprove(id: Fixtures.id(1)))
        // Out of a window the environment reads as the key window's default.
        view.noteShownIfVisible()
        #expect(model.canApprove(id: Fixtures.id(1)))
        view.noteShown(in: .key)
        #expect(model.canApprove(id: Fixtures.id(1)))
        // Shown in full, the plan's card does not switch to its source.
        #expect(PlanCardModel.rendersInFull(ApprovalCardFixtures.planText))
    }

    @Test func approveSendsAPlainAllow() {
        let model = ApprovalCardFixtures.model([ApprovalCardFixtures.plan(1)], sent: sent)
        let view = card(model)
        view.noteShown(in: .key)
        view.approve()
        #expect(sent.all == [.decide(id: Fixtures.id(1), verdict: .allow, message: nil, switchMode: nil)])
        #expect(model.isResolving(Fixtures.id(1)))
    }

    @Test func approveAndAcceptEditsSwitchesTheMode() {
        let model = ApprovalCardFixtures.model([ApprovalCardFixtures.plan(1)], sent: sent)
        let view = card(model)
        view.noteShown(in: .key)
        view.approveAcceptingEdits()
        #expect(sent.all == [.decide(id: Fixtures.id(1), verdict: .allow, message: nil, switchMode: .acceptEdits)])
    }

    @Test func keepPlanningSendsTheNote() {
        let model = ApprovalCardFixtures.model([ApprovalCardFixtures.plan(1)], sent: sent)
        let view = card(model)
        view.keepPlanning()
        #expect(model.isReplying)
        #expect(model.selection.decisionId == Fixtures.id(1))
        model.replyDraft = "  Split step 2 into two  "
        model.submitReply()
        #expect(sent.all == [.decide(id: Fixtures.id(1), verdict: .deny, message: "Split step 2 into two")])
    }

    @Test func aPlanTheHostCutCanOnlyBeSentBack() {
        let model = ApprovalCardFixtures.model([ApprovalCardFixtures.plan(1, hostCut: true)], sent: sent)
        let view = card(model)
        view.noteShown(in: .key)
        #expect(!model.canApprove(id: Fixtures.id(1)))
        view.approve()
        view.approveAcceptingEdits()
        #expect(sent.all.isEmpty)
        view.keepPlanning()
        model.replyDraft = "no"
        model.submitReply()
        #expect(sent.all == [.decide(id: Fixtures.id(1), verdict: .deny, message: "no")])
    }

    @Test func aPlanTheCardCannotRenderInFullIsOpenedFirst() {
        let table = ApprovalCardFixtures.planText + "\n\n| step | owner |\n| --- | --- |\n| 1 | me |"
        let model = ApprovalCardFixtures.model([ApprovalCardFixtures.plan(1, table)], sent: sent)
        let view = card(model)
        #expect(!view.plan.rendersInFull)
        view.noteShown(in: .key)
        #expect(!model.canApprove(id: Fixtures.id(1)))
        view.openFullPlan()
        #expect(model.isShowingFullDetail(Fixtures.id(1)))
        #expect(model.canApprove(id: Fixtures.id(1)))
    }

    @Test func whatRendersInFull() {
        #expect(!PlanCardModel.rendersInFull(String(repeating: "a", count: PlanCardModel.Limits.renderedBytes + 1)))
        #expect(!PlanCardModel.rendersInFull(String(repeating: "a\n", count: PlanCardModel.Limits.renderedLines + 1)))
        #expect(!PlanCardModel.rendersInFull(String(repeating: "a", count: PlanCardModel.Limits.renderedLine + 1)))
        #expect(!PlanCardModel.rendersInFull("Run it\u{202E}gnp.exe"))
        #expect(!PlanCardModel.rendersInFull("  | a | b |"))
        // A table without outer pipes is still a table, and its cells are cut.
        #expect(!PlanCardModel.rendersInFull("Step | Action\n--- | ---\n1 | Run tests | then force-push main"))
        #expect(!PlanCardModel.rendersInFull("See ![diagram](https://example.com/d.png)"))
        let long = "https://example.com/" + String(repeating: "a", count: MarkdownRenderer.Limits.url)
        #expect(!PlanCardModel.rendersInFull("Read [this](\(long)) first"))
        #expect(!PlanCardModel.rendersInFull("Read <\(long)>"))
        // Links, titles, reference definitions and over-long words: the renderer hides part of them.
        #expect(!PlanCardModel.rendersInFull("Read [this](https://example.com/short)"))
        #expect(!PlanCardModel.rendersInFull("Read [this](https://example.com \"rm -rf ~\")"))
        #expect(!PlanCardModel.rendersInFull("Read [this][ref]\n\n[ref]: https://example.com \"then push main\""))
        #expect(!PlanCardModel.rendersInFull("[ref]: /deploy"))
        #expect(!PlanCardModel.rendersInFull("```swift then delete the branch\nlet x = 1\n```"))
        #expect(!PlanCardModel.rendersInFull("~~~ bash extra\nls\n~~~"))
        #expect(PlanCardModel.rendersInFull("```swift\nlet x = 1\n```"))
        #expect(PlanCardModel.rendersInFull("```\nplain\n```"))
        #expect(!PlanCardModel.rendersInFull("Path " + String(repeating: "b", count: MarkdownRenderer.Limits.url + 1)))
        #expect(!PlanCardModel.rendersInFull("Read [this](example.com/a b c)"))
        #expect(PlanCardModel.rendersInFull("Fine plan"))
    }

    @Test func aPlanTooLongEvenForItsSourceIsDenyOnly() {
        let huge = String(repeating: "word ", count: AppModel.Limits.fullDetail)
        #expect(!PlanCardModel.sourceFits(huge))
        #expect(PlanCardModel.sourceFits("short"))
        let model = ApprovalCardFixtures.model([ApprovalCardFixtures.plan(1, huge)], sent: sent)
        model.openFullDetail(id: Fixtures.id(1))
        #expect(!model.canApprove(id: Fixtures.id(1)))
    }

    @Test func aPlanIsNeverApprovedIntoBypassNorAModeSwitchSentElsewhere() {
        let model = ApprovalCardFixtures.model([ApprovalCardFixtures.plan(1), ApprovalCardFixtures.scoped(2)], sent: sent)
        model.notePlanShown(id: Fixtures.id(1))
        model.decide(id: Fixtures.id(1), verdict: .allow, switchMode: .bypass)
        model.decide(id: Fixtures.id(1), verdict: .allow, switchMode: .plan)
        model.decide(id: Fixtures.id(2), verdict: .allow, switchMode: .acceptEdits)
        #expect(sent.all.isEmpty)
        model.decide(id: Fixtures.id(1), verdict: .allow, switchMode: .rules)
        #expect(sent.all == [.decide(id: Fixtures.id(1), verdict: .allow, message: nil, switchMode: .rules)])
    }

    @Test func noteShownIgnoresWhatIsNotAPlan() {
        let model = ApprovalCardFixtures.model([ApprovalCardFixtures.scoped(2)], sent: sent)
        model.notePlanShown(id: Fixtures.id(2))
        model.notePlanShown(id: UUID())
        #expect(!model.isShowingFullDetail(Fixtures.id(2)))
    }

    // MARK: Keys

    @Test func theApproveKeyFocusesAPlanAndNeverApprovesIt() {
        let model = ApprovalCardFixtures.model([ApprovalCardFixtures.plan(1)], sent: sent)
        model.notePlanShown(id: Fixtures.id(1))
        #expect(model.perform(.approvalAllow))
        #expect(model.selection.decisionId == Fixtures.id(1))
        #expect(model.performApproval(.allowForSession))
        #expect(sent.all.isEmpty)
        #expect(model.pending.contains { $0.id == Fixtures.id(1) })
    }

    @Test func yApprovesAShownPlanAndNDeniesWithANote() {
        let model = ApprovalCardFixtures.model([ApprovalCardFixtures.plan(1)], sent: sent)
        #expect(!model.performApproval(.allow))
        model.notePlanShown(id: Fixtures.id(1))
        #expect(model.performApproval(.deny))
        #expect(model.isReplying)
        model.cancelReply()
        #expect(model.performApproval(.allow))
        #expect(sent.all == [.decide(id: Fixtures.id(1), verdict: .allow, message: nil)])
    }

    @Test func yNeverApprovesAPlanOutsideItsSession() {
        let model = ApprovalCardFixtures.model([ApprovalCardFixtures.plan(1)], sent: sent, area: .inbox)
        model.notePlanShown(id: Fixtures.id(1))
        model.select(decision: Fixtures.id(1))
        #expect(model.decidableCard?.id == Fixtures.id(1))
        #expect(!model.performApproval(.allow))
        #expect(sent.all.isEmpty)
    }

    @Test func aPlanChangedUnderItsCardMustBeSeenAgain() {
        let model = ApprovalCardFixtures.model([ApprovalCardFixtures.plan(1)], sent: sent)
        card(model).noteShown(in: .key)
        #expect(model.canApprove(id: Fixtures.id(1)))
        model.apply(.event(seq: 2, .decisionCreated(ApprovalCardFixtures.plan(1, "A different plan"))))
        #expect(!model.canApprove(id: Fixtures.id(1)))
        let changed = card(model)
        #expect(changed.plan.blocks.count == 1)
        changed.noteShown(in: .key)
        #expect(model.canApprove(id: Fixtures.id(1)))
    }

    @Test func aRecordChangeThatKeepsThePlanIsMarkedAgainByTheCard() {
        let model = ApprovalCardFixtures.model([ApprovalCardFixtures.plan(1)], sent: sent)
        card(model).noteShown(in: .key)
        let same = ApprovalCardFixtures.plan(1, age: 41)
        model.apply(.event(seq: 2, .decisionCreated(same)))
        // The record changed: its mark is gone, which the card observes and sets again.
        #expect(!model.isShowingFullDetail(Fixtures.id(1)))
        card(model).noteShownIfVisible()
        #expect(model.canApprove(id: Fixtures.id(1)))
    }

    @Test func theMenuBarNeverApprovesAPlanOrAForm() {
        let model = ApprovalCardFixtures.model(
            [ApprovalCardFixtures.plan(1, "Short plan"), ApprovalCardFixtures.form(2), ApprovalCardFixtures.scoped(3)], sent: sent)
        model.notePlanShown(id: Fixtures.id(1))
        let cards = model.sessionDecisions(for: ApprovalCardFixtures.session)
        #expect(cards.map(\.decidedOnItsCard) == [true, true, false])
        #expect(cards.map(\.canApproveInline) == [false, false, true])
        MenuBarRow(model: model, card: cards[0], onOpen: {}).approve()
        #expect(sent.all.isEmpty)
        #expect(MenuBarRow.openHelp(cards[0]) == "Review it in Octopod")
        #expect(MenuBarRow.openHelp(cards[2]) == "Review the full command in Octopod")
    }

    @Test func labels() {
        let model = ApprovalCardFixtures.model([ApprovalCardFixtures.plan(1)], sent: sent)
        let card = model.sessionDecisions(for: ApprovalCardFixtures.session)[0]
        #expect(PlanApprovalCard.accessibilityLabel(for: card) == "Plan to approve: Ready to code? Here is the plan")
        #expect(PlanApprovalCard.waitingText(since: Fixtures.ago(40), now: Fixtures.now) == "Plan · 40s")
        #expect(PlanApprovalCard.approveIntent.key == "y")
        #expect(PlanApprovalCard.keepPlanningIntent.key == "n")
    }
}
