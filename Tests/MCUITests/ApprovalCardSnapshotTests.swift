import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// U4: the plan card, the form card, the scope control and a secret question, dark and light.
@MainActor
struct ApprovalCardSnapshotTests {
    let sent = SentMessages()

    func model(_ pending: [DecisionRecord], area: AppArea = .sessions) -> AppModel {
        ApprovalCardFixtures.model(pending, sent: sent, area: area)
    }

    func stack(_ model: AppModel) -> some View {
        Canvas(alignment: .topLeading) {
            InlineApprovals(model: model, sessionId: ApprovalCardFixtures.session)
        }
    }

    @Test func planCard() {
        let model = model([ApprovalCardFixtures.plan(1), ApprovalCardFixtures.scoped(2)])
        model.notePlanShown(id: Fixtures.id(1))
        assertAppearances(of: stack(model), size: CGSize(width: 760, height: 440), named: "plan-card")
    }

    @Test func planCardKeepPlanning() {
        let model = model([ApprovalCardFixtures.plan(1, hostCut: true)])
        model.beginReply()
        model.replyDraft = "Split step 2"
        assertAppearances(of: stack(model), size: CGSize(width: 760, height: 460), named: "plan-card-note")
    }

    @Test func planCardOpenedSource() {
        let table = ApprovalCardFixtures.planText + "\n\n| step | owner |\n| --- | --- |"
        let model = model([ApprovalCardFixtures.plan(1, table)])
        model.openFullDetail(id: Fixtures.id(1))
        assertAppearances(of: stack(model), size: CGSize(width: 760, height: 460), named: "plan-card-source")
    }

    @Test func planCardNotYetOpened() {
        let table = ApprovalCardFixtures.planText + "\n\n| step | owner |\n| --- | --- |"
        let model = model([ApprovalCardFixtures.plan(1, table)])
        assertAppearances(of: stack(model), size: CGSize(width: 760, height: 460), named: "plan-card-closed")
    }

    @Test func formCard() {
        let model = model([ApprovalCardFixtures.form(1, ApprovalCardFixtures.richPrompt), ApprovalCardFixtures.form(2)])
        assertAppearances(of: stack(model), size: CGSize(width: 760, height: 480), named: "form-card")
    }

    @Test func formCardDeclineOnly() {
        let model = model([ApprovalCardFixtures.form(1, hostCut: true)])
        model.apply(.reconnecting(attempt: 1))
        assertAppearances(of: stack(model), size: CGSize(width: 760, height: 360), named: "form-card-decline-only")
    }

    @Test func formCardUnsupportedField() {
        let prompt = FormPrompt(message: "Sign the release", fields: [
            FormField(key: "name", label: "Release name", kind: .text, required: true),
            FormField(key: "sig", label: "Signature", kind: .unknown, required: true),
        ], url: nil)
        let model = model([ApprovalCardFixtures.form(1, prompt)])
        assertAppearances(of: stack(model), size: CGSize(width: 760, height: 360), named: "form-card-unsupported")
    }

    @Test func scopeControlWhileReconnecting() {
        let model = model([ApprovalCardFixtures.scoped(1)])
        model.apply(.reconnecting(attempt: 1))
        assertAppearances(of: stack(model), size: CGSize(width: 760, height: 260), named: "scope-control-reconnecting")
    }

    @Test func formCardWhileReconnecting() {
        let model = model([ApprovalCardFixtures.form(1)])
        model.apply(.reconnecting(attempt: 1))
        assertAppearances(of: stack(model), size: CGSize(width: 760, height: 360), named: "form-card-reconnecting")
    }

    @Test func planCardWhileReconnecting() {
        let model = model([ApprovalCardFixtures.plan(1)])
        model.notePlanShown(id: Fixtures.id(1))
        model.apply(.reconnecting(attempt: 1))
        assertAppearances(of: stack(model), size: CGSize(width: 760, height: 440), named: "plan-card-reconnecting")
    }

    @Test func planInTheInboxWhileReconnecting() {
        let model = model([ApprovalCardFixtures.plan(1), ApprovalCardFixtures.scoped(2)], area: .inbox)
        model.notePlanShown(id: Fixtures.id(1))
        model.apply(.reconnecting(attempt: 1))
        assertAppearances(of: InboxView(model: model), size: CGSize(width: 900, height: 760), named: "plan-inbox-reconnecting")
    }

    @Test func scopeControl() {
        let model = model([ApprovalCardFixtures.scoped(1)])
        assertAppearances(of: stack(model), size: CGSize(width: 760, height: 260), named: "scope-control")
    }

    @Test func scopeControlInTheInbox() {
        let model = model([ApprovalCardFixtures.scoped(1), ApprovalCardFixtures.plan(2)], area: .inbox)
        assertAppearances(of: InboxView(model: model), size: CGSize(width: 900, height: 760), named: "scope-control-inbox")
    }

    @Test func secretQuestion() {
        let model = model([ApprovalCardFixtures.secretQuestion(1)])
        model.setOther("ghp_s3cretTokenValue", section: 0, in: Fixtures.id(1))
        assertAppearances(of: stack(model), size: CGSize(width: 760, height: 300), named: "secret-question")
    }
}
