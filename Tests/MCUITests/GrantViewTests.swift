import AppKit
import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// The places a standing grant shows outside its own views: the window, a goal's row, the cards
/// a grant carried out, and the laptop's Settings page.
@MainActor
@Suite(.timeLimit(.minutes(15))) struct GrantViewTests {
    typealias G = GrantUITests

    /// Lays `view` out once, offscreen, so its body runs.
    func render(_ view: some View, size: CGSize = CGSize(width: 900, height: 700)) {
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        host.frame = CGRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        _ = host.fittingSize
    }

    @Test func theWindowShowsTheChipAndTheSheet() {
        let (model, _) = G.model(live: [G.grant()])
        model.openGrantSheet(for: AssistantFixtures.goal())
        render(RootView(model: model, terminalHost: nil))
        #expect(model.grants.sheet != nil && !model.liveGrants.isEmpty)
    }

    @Test func theSheetsFieldsChangeOnlyTheDraft() {
        let (model, sent) = G.model()
        sent.clear()
        model.openGrantSheet(for: AssistantFixtures.goal())
        let sheet = GrantSheet(model: model, draft: try! #require(model.grants.sheet))
        sheet.field(\.hours).wrappedValue = 5
        sheet.field(\.worktreeOnly).wrappedValue = false
        #expect(model.grants.sheet?.hours == 5 && model.grants.sheet?.worktreeOnly == false && sheet.field(\.hours).wrappedValue == 5)
        // While a grant is being given the sheet holds still.
        #expect(model.grants.beginGiving())
        sheet.field(\.hours).wrappedValue = 1
        #expect(model.grants.sheet?.hours == 5 && sent.all.isEmpty)
    }

    @Test func aGoalsRowOffersTheSheetOnlyWhileGrantsAreOn() {
        let (model, _) = G.model()
        let plan = AssistantFixtures.plan
        let row = GoalRow(model: model, plan: plan, isSelected: false, onTap: { _ in })
        render(row, size: CGSize(width: 520, height: 40))
        row.grant()
        #expect(model.grants.sheet?.goalId == plan.goal.id)
        #expect(GoalRow.grantHelp == "Let the Supervisor run this…")
    }

    @Test func aProposedGrantsCardOpensTheSheetOrSaysGrantsAreOff() {
        let draft = GrantDraft(scope: .controlOwnSessions, projectPath: G.path, durationSeconds: 3_600)!
        let (model, _) = G.model()
        let proposals = ActionProposals(.giveGrant(draft), projectPath: G.path)
        render(ThreadActionCards(model: model, messageId: Fixtures.id(1), proposals: proposals, surface: .project), size: CGSize(width: 520, height: 200))
        GrantProposalCard(model: model, draft: draft).review()
        #expect(model.grants.sheet?.kind == .controlOwnSessions)
        let (off, _) = G.model(enabled: false)
        render(GrantProposalCard(model: off, draft: draft), size: CGSize(width: 520, height: 160))
        #expect(GrantProposalCard.offText.contains("Settings › Supervisor"))
    }

    @Test func aCardCarriedOutUnderAGrantSaysDoneUnderYourGrant() {
        let brief = AssistantFixtures.brief("Step")
        let message = AssistantFixtures.message(1, .startBrief(brief))
        let (model, _) = AssistantFixtures.page([message])
        let record = AssistantFixtures.record(message)
        model.apply(.proposalUpdated(SupervisorProposal(
            id: record.id, messageId: message.id, action: record.action, state: .done, doneBy: .grant(UUID()))))
        let card = AssistantCardFooter(model: model, record: model.proposalRecord(messageId: message.id), surface: .project,
                                       title: "Start session", symbol: "play.fill", enabled: true, doneText: "Started")
        render(card, size: CGSize(width: 520, height: 60))
        #expect(model.availability(of: model.proposalRecord(messageId: message.id)) == .past(.done))
    }

    @Test func aSentControlOrMessageReadsDoneUnderYourGrant() throws {
        let session = SessionInfo(id: "s-own", name: "atelier-a11c", projectPath: G.path, status: .working, lastActivity: Fixtures.ago(60),
                                  task: nil, drive: .structured)
        let control = ThreadMessage(id: Fixtures.id(61), projectPath: G.path, role: .supervisor, body: "x", at: Fixtures.ago(30), ideaId: nil,
                                    action: .sessionControl(sessionId: "s-own", control: .interrupt, reason: "stuck"),
                                    started: ProposalStart(sessionId: "s-own", at: Fixtures.ago(10)))
        let reply = ThreadMessage(id: Fixtures.id(62), projectPath: G.path, role: .supervisor, body: "x", at: Fixtures.ago(30), ideaId: nil,
                                  action: .replyToSession(sessionId: "s-own", text: "Carry on"),
                                  started: ProposalStart(sessionId: "s-own", at: Fixtures.ago(10)))
        let model = Models.projectPage(state: ProjectFixtures.state(thread: [control, reply]))
        let sent = SentMessages()
        model.onSend = { sent.record($0) }
        model.apply(hostFeatures: [.supervisorAssistant, .grants])
        model.apply(.event(seq: 1, .snapshot(sessions: [session], pending: [])))
        let grant = UUID()
        for message in [control, reply] {
            model.apply(.proposalUpdated(SupervisorProposal(
                id: UUID(), messageId: message.id, action: message.action!, state: .done, doneBy: .grant(grant))))
        }
        let proposal = try #require(model.controlProposal(control.id))
        #expect(SessionControlCard.state(proposal, messageId: control.id, in: model) == .done(AssistantCardFooter.grantDoneText))
        // A message the host marked sent is not sent again from this client.
        let page = try #require(model.projectPage)
        let replyModel = try #require(page.replyProposal(reply.id))
        #expect(model.isReplySent(reply.id))
        model.sendProposedReply(messageId: reply.id)
        #expect(!sent.all.contains { if case .sendText = $0 { true } else { false } })
        render(ReplyProposalCard(model: model, messageId: reply.id, proposal: replyModel), size: CGSize(width: 520, height: 160))
        // Without a page nothing reads as sent.
        let bare = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        #expect(!bare.isReplySent(reply.id))
    }

    @Test func aProposedMessageIsClaimedByTheHostAndARefusalFreesTheCard() throws {
        let model = Models.projectPage()
        let sent = SentMessages()
        model.onSend = { sent.record($0) }
        let session = try #require(model.projectPageSessions.first)
        let message = LogoFixtures.proposal(7, .replyToSession(sessionId: session.id, text: "Please run the tests."))
        model.apply(.threadMessage(message))
        model.apply(hostFeatures: [.supervisorAssistant, .grants])
        sent.clear()
        model.sendProposedReply(messageId: message.id)
        let path = try #require(model.projectPage?.projectPath)
        #expect(sent.all == [.sendProposedReply(messageId: message.id, projectPath: path, text: "Please run the tests.")])
        #expect(model.isReplySent(message.id))
        let request = ClientMessage.sendProposedReply(messageId: message.id, projectPath: path, text: "Please run the tests.")
        model.apply(.failure(HostError(.refused, message: "that message was already sent", subject: request.errorSubject)))
        #expect(!model.isReplySent(message.id))
        // Another request's refusal frees nothing.
        model.sendProposedReply(messageId: message.id)
        model.apply(.failure(HostError(.refused, message: "no", subject: HostErrorSubject(request: RequestName.giveGrant))))
        #expect(model.isReplySent(message.id))
    }

    @Test func aLaptopsSettingsPageListsTheActivity() {
        let (model, sent) = G.model()
        sent.clear()
        render(SupervisorSettingsPage(host: nil, key: nil, budget: nil, model: model), size: CGSize(width: 600, height: 900))
        #expect(sent.all.contains(.auditEntries))
    }

    @Test func anOlderHostsErrorEndsAGrantBeingGiven() {
        let (model, _) = G.model()
        model.openGrantSheet(for: AssistantFixtures.goal())
        #expect(model.grants.beginGiving())
        model.apply(.error("something went wrong"))
        #expect(!model.grants.giving && model.grants.sheet != nil)
    }

    @Test func aCardDoneUnderAGrantEndsItsSessionOnASecondClick() throws {
        let brief = AssistantFixtures.brief("Step")
        let message = AssistantFixtures.message(1, .startBrief(brief))
        let (model, sent) = AssistantFixtures.page([message])
        let record = AssistantFixtures.record(message)
        let done = SupervisorProposal(id: record.id, messageId: message.id, action: record.action, state: .done, doneBy: .grant(UUID()))
        model.apply(.proposalUpdated(done))
        model.apply(hostFeatures: [.supervisorAssistant, .assistantEdits, .grants])
        let session = SessionInfo(id: "s-g", name: "atelier", projectPath: G.path, status: .working, lastActivity: Fixtures.ago(5), task: nil)
        model.apply(.event(seq: 9, .snapshot(sessions: [session], pending: [])))
        #expect(model.grantSession(of: done) == nil)
        model.apply(.grants(GrantsState(enabled: true, live: [], sessions: ["s-g"], starts: [GrantStart(proposalId: done.id, sessionId: "s-g")])))
        #expect(model.grantSession(of: done)?.id == "s-g")
        #expect(model.grantSession(of: record) == nil)
        let end = GrantSessionEnd(model: model, record: done)
        render(end, size: CGSize(width: 300, height: 40))
        sent.clear()
        end.press(session)
        #expect(sent.all.isEmpty && model.grants.endingSession == "s-g")
        render(end, size: CGSize(width: 300, height: 40))
        end.press(session)
        #expect(sent.all == [.retire(sessionId: "s-g")] && model.grants.endingSession == nil)
        render(BriefCard(model: model, record: done, brief: BriefCardModel(brief), surface: .project), size: CGSize(width: 560, height: 400))
        #expect(GrantSessionEnd.title == "End session" && GrantSessionEnd.confirmTitle == "End it now?")
    }

    @Test func anActivityRowShowsItsCard() {
        let brief = AssistantFixtures.brief("Step")
        let message = AssistantFixtures.message(1, .startBrief(brief))
        let (model, _) = AssistantFixtures.page([message])
        let record = AssistantFixtures.record(message)
        let row = GrantActivity(kind: .used, at: Fixtures.now, grant: G.grant(), proposalId: record.id, outcome: .started, messageId: message.id)
        render(ActivityRow(model: model, row: row), size: CGSize(width: 560, height: 40))
        ActivityRow(model: model, row: row).show()
        #expect(model.assistantCards.focused == record.id && model.projectPage?.projectPath == G.path)
        let elsewhere = GrantActivity(kind: .used, at: Fixtures.now, grant: G.grant(), proposalId: UUID(), outcome: .refused, messageId: UUID())
        model.showGrantActivity(elsewhere)
        let card = GrantProposalCard(model: model, draft: GrantDraft(scope: .controlOwnSessions, projectPath: G.path, goalId: UUID(),
                                                                       durationSeconds: 60)!)
        render(card, size: CGSize(width: 520, height: 200))
    }

    @Test func theChipsMenuRevokesOneGrantOrInterruptsItsSessionsToo() {
        let grant = G.grant()
        let (model, sent) = G.model(live: [grant])
        sent.clear()
        let chip = GrantChip(model: model)
        render(chip, size: CGSize(width: 700, height: 40))
        render(chip.grantSection(grant), size: CGSize(width: 300, height: 80))
        chip.revoke(grant.id)
        chip.revokeAndInterrupt(grant.id)
        chip.revokeAll()
        #expect(sent.all == [
            .revokeGrants(id: grant.id, interruptSessions: false), .revokeGrants(id: grant.id, interruptSessions: true),
            .revokeGrants(id: nil),
        ])
        #expect(GrantChip.revokeAllTitle == "Revoke all grants" + ShortcutCatalog.helpSuffix(ShortcutCatalog.hint(for: .revokeAllGrants)))
        // A host without grants is asked nothing.
        let off = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        let offSent = SentMessages()
        off.onSend = { offSent.record($0) }
        off.apply(.connected)
        off.revokeGrant(grant.id)
        off.requestGrantActivity()
        #expect(offSent.all.isEmpty)
    }

    @Test func theEndButtonEndsTheSessionItNames() {
        let session = SessionInfo(id: "s-g", name: "atelier", projectPath: G.path, status: .working, lastActivity: Fixtures.ago(5), task: nil)
        let button = ChoiceButton(value: session, choose: { _ in }) { Text("End") }
        render(button, size: CGSize(width: 120, height: 30))
        var ended: [String] = []
        ChoiceButton(value: session, choose: { ended.append($0.id) }) { Text("End") }.pick()
        #expect(ended == ["s-g"])
    }

    @Test func theSheetSaysWhatItGivesAndAnotherKindStartsItsCountAgain() throws {
        let (model, _) = G.model()
        let draft = GrantSheetDraft(projectPath: G.path)
        // Drawn before the model holds a sheet: the draft it opened with.
        render(GrantSheet(model: model, draft: draft), size: CGSize(width: 520, height: 600))
        #expect(GrantSheet.place(draft).hasSuffix(" · any of its goals"))
        var three = draft
        three.count = 3
        #expect(GrantSheet.countText(three) == "At most 3 sessions" && GrantSheet.countText(draft) == "At most 1 session")
        model.openGrantSheet(for: AssistantFixtures.goal())
        let sheet = GrantSheet(model: model, draft: try #require(model.grants.sheet))
        sheet.field(\.kind).wrappedValue = .messageOwnSessions
        sheet.kindChanged(.startSessions, .messageOwnSessions)
        #expect(model.grants.sheet?.count == 4)
        sheet.kindChanged(.messageOwnSessions, .controlOwnSessions)
        #expect(model.grants.sheet?.count == 1)
        // While a grant is being given the sheet says so.
        #expect(model.grants.beginGiving())
        render(sheet, size: CGSize(width: 520, height: 600))
    }

    @Test func aGrantProposedForSessionsFillsTheSheetAsProposed() throws {
        let start = GrantDraft(scope: .startSessions(max: 2, modes: [.plan, .rules], worktreeOnly: false), projectPath: G.path,
                               durationSeconds: 7_200)!
        let sheet = GrantSheetDraft(proposed: start, goalTitle: nil)
        #expect(sheet.count == 2 && sheet.allowsRules && !sheet.worktreeOnly && sheet.hours == 2)
        let control = GrantDraft(scope: .controlOwnSessions, projectPath: G.path, durationSeconds: 3_600)!
        var controlSheet = GrantSheetDraft(proposed: control, goalTitle: nil)
        #expect(controlSheet.scope == .controlOwnSessions)
        controlSheet.kind = .startSessions
        #expect(controlSheet.draft?.scope == .startSessions(max: 1, modes: [.plan], worktreeOnly: true))
        // A goal the board holds is named by its title, cleaned.
        let (model, _) = AssistantFixtures.page([])
        #expect(model.goalTitle(AssistantFixtures.goalId) == AssistantFixtures.plan.goal.title)
        #expect(model.goalTitle(UUID()) == nil && model.goalTitle(nil) == nil)
        // A message the grants do not answer is not theirs.
        #expect(!model.grants.apply(.boardState([])))
    }

    @Test(.timeLimit(.minutes(1))) func aGrantSignedAfterTheLinkWentIsNotSentAndFreesTheSheet() async throws {
        let signer = HeldSigner()
        let (model, sent) = G.model()
        model.presenceSigner = signer
        sent.clear()
        model.openGrantSheet(for: AssistantFixtures.goal())
        model.giveGrant()
        #expect(await waitUntil { signer.prompts == 1 })
        model.apply(.reconnecting(attempt: 1))
        signer.release()
        await confirmed(model)
        #expect(sent.all.isEmpty && !model.grants.giving)
    }
}
