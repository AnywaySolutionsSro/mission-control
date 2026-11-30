import AppKit
import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// The assistant's cards as drawn and pressed: before their record arrives (nothing can be
/// done), with it (each button acts on that record), the frame's keys and focus, and the
/// brief's start sheet.
@MainActor
@Suite(.timeLimit(.minutes(15))) struct AssistantCardViewTests {
    typealias A = AssistantFixtures

    /// Lays `view` out once, offscreen, so its body runs.
    func render(_ view: some View, size: CGSize = CGSize(width: 560, height: 700)) {
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        host.frame = CGRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        _ = host.fittingSize
    }

    static let globalNote = SupervisorNote(
        id: Fixtures.id(995), projectPath: "", text: "Answer in English.", createdAt: Fixtures.ago(9), scope: .global)

    /// One message of each card kind, their records open, and the global note a retirement names.
    func page() -> (AppModel, SentMessages, [ThreadMessage]) {
        let messages = [
            A.message(1, .savePlan(SupervisorCardTests.longPlan(steps: 2, goal: A.goalId))),
            A.message(2, .startBrief(A.brief("SessionBrain"))),
            A.message(3, .startBriefs([A.brief("One"), A.brief("Two")])),
            A.message(4, .retireNote(noteId: Self.globalNote.id, reason: "Outdated.", replacement: "Answer in the user's language.")),
            A.message(5, .saveNote(projectPath: A.path, text: "We ship on Fridays.", kind: .decision, reason: "Fewer pages.", scope: .global)),
        ]
        let (model, sent) = A.page(messages)
        model.apply(.globalNotes([Self.globalNote]))
        return (model, sent, messages)
    }

    func kind(_ model: AppModel, _ message: ThreadMessage) throws -> AssistantCardKind {
        try #require(model.assistantCard(messageId: message.id, action: message.action))
    }

    @Test func aCardWithoutItsRecordIsDrawnAndOffersNothing() throws {
        let (model, sent, messages) = page()
        sent.clear()
        for message in messages {
            let kind = try kind(model, message)
            for surface in [CardSurface.project, .panel] {
                render(AssistantCard(model: model, messageId: UUID(), kind: kind, surface: surface))
            }
            if case .retire(let retire) = kind { #expect(retire.isGlobal) }
            if case .note(let note) = kind { #expect(note.isGlobal) }
        }
        #expect(model.availability(of: nil) == .inert)
        // Its buttons have no record to act on.
        let footer = AssistantCardFooter(
            model: model, record: nil, surface: .project, title: "Save", symbol: "x", enabled: true, doneText: "Saved")
        footer.act()
        footer.dismiss()
        guard case .brief(let brief) = try kind(model, messages[1]), case .batch(let briefs) = try kind(model, messages[2]),
              case .plan(let plan) = try kind(model, messages[0]), case .retire(let retire) = try kind(model, messages[3]),
              case .note(let note) = try kind(model, messages[4]) else {
            Issue.record("expected each kind")
            return
        }
        BriefCard(model: model, record: nil, brief: brief, surface: .project).edit()
        BriefCard(model: model, record: nil, brief: brief, surface: .project).expand()
        BatchRow(model: model, record: nil, row: 0, brief: briefs[0], isTicked: false).toggle()
        BatchRow(model: model, record: nil, row: 0, brief: briefs[0], isTicked: false).expand()
        PlanCard(model: model, record: nil, plan: plan, surface: .project).expand()
        RetireNoteCard(model: model, record: nil, retire: retire, surface: .project).expand()
        RecordNoteCard(model: model, record: nil, note: note, surface: .project).expand()
        #expect(A.sentWithoutBoard(sent).isEmpty && model.assistantCards.opened.isEmpty && model.assistantCards.briefSheet == nil)
    }

    @Test func eachCardsButtonsActOnItsRecord() throws {
        let (model, sent, messages) = page()
        sent.clear()
        let records = try messages.map { try #require(model.proposalRecord(messageId: $0.id)) }
        guard case .brief(let brief) = try kind(model, messages[1]), case .batch(let briefs) = try kind(model, messages[2]),
              case .plan(let plan) = try kind(model, messages[0]), case .retire(let retire) = try kind(model, messages[3]),
              case .note(let note) = try kind(model, messages[4]) else {
            Issue.record("expected each kind")
            return
        }
        PlanCard(model: model, record: records[0], plan: plan, surface: .project).expand()
        BriefCard(model: model, record: records[1], brief: brief, surface: .project).expand()
        BatchRow(model: model, record: records[2], row: 1, brief: briefs[1], isTicked: true).expand()
        RetireNoteCard(model: model, record: records[3], retire: retire, surface: .project).expand()
        RecordNoteCard(model: model, record: records[4], note: note, surface: .project).expand()
        #expect(model.isOpened(records[0].id) && model.isOpened(records[1].id) && model.isOpened(records[2].id, row: 1))
        #expect(model.isOpened(records[3].id) && model.isOpened(records[4].id))
        // A batch's tick toggles its row.
        let ticked = model.assistantCards.ticked(records[2].id, count: 2)
        BatchRow(model: model, record: records[2], row: 1, brief: briefs[1], isTicked: true).toggle()
        #expect(model.assistantCards.ticked(records[2].id, count: 2) != ticked)
        // Opened, each card is drawn with its record.
        for (message, record) in zip(messages, records) {
            render(AssistantCard(model: model, messageId: message.id, kind: try kind(model, message), surface: .project))
            #expect(model.availability(of: record) == .ready)
        }
        // The footer's buttons: the note is saved, the retirement dismissed.
        let footer = { (record: SupervisorProposal) in
            AssistantCardFooter(model: model, record: record, surface: .project, title: "Go", symbol: "x", enabled: true, doneText: "Done")
        }
        footer(records[4]).act()
        footer(records[3]).dismiss()
        #expect(A.sentWithoutBoard(sent) == [.actOnProposal(id: records[4].id), .dismissProposalRecord(id: records[3].id)])
    }

    @Test func theFramesKeysGoToTheModelAndAClickFocusesOrLetsGo() throws {
        let (model, _, messages) = page()
        let record = try #require(model.proposalRecord(messageId: messages[1].id))
        let frame = AssistantCardFrame(model: model, record: record, surface: .project) { Text("Card") }
        render(frame, size: CGSize(width: 400, height: 80))
        frame.focusMoved(false, true)
        #expect(model.assistantCards.focused == record.id && model.assistantCards.focusedSurface == .project)
        render(frame, size: CGSize(width: 400, height: 80))
        // A key that is not a card's is left alone; one that is reaches the model.
        #expect(frame.handle(FakeKeyPress(key: "q", modifiers: [])) == .ignored)
        #expect(frame.handle(FakeKeyPress(key: .escape, modifiers: [])) == .handled)
        frame.focusMoved(false, true)
        frame.focusMoved(true, false)
        #expect(model.assistantCards.focused == nil)
        // Without a record there is nothing to focus.
        let bare = AssistantCardFrame(model: model, record: nil, surface: .project) { Text("Card") }
        bare.focusMoved(false, true)
        #expect(model.assistantCards.focused == nil)
    }

    @Test func aPlanWithHiddenCharactersSaysWhyItCannotBeSaved() throws {
        let draft = PlanDraft(
            goalId: nil, goalTitle: "Ship\u{200B} it", projectPath: A.path, steps: [DraftStep(title: "One", workflow: .implement)],
            baseRevision: nil)
        let message = A.message(9, .savePlan(draft))
        let (model, _) = A.page([message])
        guard case .plan(let plan) = try kind(model, message) else {
            Issue.record("expected a plan")
            return
        }
        #expect(!plan.intact)
        render(PlanCard(model: model, record: model.proposalRecord(messageId: message.id), plan: plan, surface: .project))
        #expect(!model.canAct(.plan(plan), id: try #require(model.proposalRecord(messageId: message.id)).id))
    }

    @Test func theBriefsSheetOpensFromItsCardAndShowsWhatItWillStart() throws {
        let message = A.message(2, .startBrief(A.brief("SessionBrain", effort: nil)))
        let (model, sent) = A.page([message])
        let record = try #require(model.proposalRecord(messageId: message.id))
        guard case .brief(let brief) = try kind(model, message) else {
            Issue.record("expected a brief")
            return
        }
        let card = BriefCard(model: model, record: record, brief: brief, surface: .project)
        #expect(card.sheet.wrappedValue == nil)
        card.edit()
        let draft = try #require(card.sheet.wrappedValue)
        render(card)
        render(card.sheetView(draft), size: CGSize(width: 560, height: 700))
        #expect(!BriefSheet.facts(draft).contains("effort"))
        // Setting the sheet to something keeps it; clearing it closes it.
        card.sheet.wrappedValue = draft
        #expect(model.assistantCards.briefSheet == draft)
        // A title emptied out: the sheet says what a title and a prompt may be.
        let sheet = BriefSheet(model: model, draft: draft)
        sheet.field(\.title).wrappedValue = "  "
        #expect(BriefSheet.refusal(try #require(model.assistantCards.briefSheet)) != nil)
        render(sheet)
        // An edited version is checked by the Studio first; the sheet says so while it waits.
        sheet.field(\.title).wrappedValue = "SessionBrain, smaller"
        sent.clear()
        model.startBriefSheet()
        #expect(model.assistantCards.briefSheet?.submitting == true)
        render(sheet)
        #expect(A.sentWithoutBoard(sent).count == 1)
        card.sheet.wrappedValue = nil
        #expect(model.assistantCards.briefSheet == nil)
        // A sheet drawn after it closed reads the draft it opened with.
        #expect(sheet.field(\.title).wrappedValue == draft.title)
        sheet.field(\.title).wrappedValue = "Ignored"
        #expect(model.assistantCards.briefSheet == nil)
    }

    @Test func aHooksTestCardKeepsWhatShowAllOpened() throws {
        let proposal = try #require(HookTestProposalModel(HookTestFixtures.action(sample: HookTestFixtures.longSample), ran: false))
        let card = HookTestCard(model: Models.typical(), messageId: Fixtures.id(1), proposal: proposal)
        render(card)
        // "Show all" keeps the opened texts (the card's state); the gates it draws then allow
        // the run, as these do.
        card.openCommand()
        card.openSample()
        let opened = FullTextGate.opened(proposal.sample, openedText: proposal.sample, intact: proposal.intact)
        #expect(opened.allowsAction && FullTextGate.opened(proposal.command, openedText: proposal.command, intact: true).allowsAction)
    }

    @Test func aProposedNoteTheProjectHoldsOrIsSavingSaysSo() throws {
        let saved = SupervisorNote(id: Fixtures.id(996), projectPath: A.path, text: "We ship on Fridays.", createdAt: Fixtures.ago(9))
        let model = Models.projectPage(state: ProjectFixtures.state(thread: [], notes: [saved]))
        let page = try #require(model.projectPage)
        let held = try #require(NoteProposalModel(.saveNote(projectPath: A.path, text: "We ship on Fridays."), projectPath: A.path))
        #expect(page.noteBlock(held.text) == .saved)
        render(NoteCard(model: model, messageId: Fixtures.id(1), proposal: held), size: CGSize(width: 520, height: 200))
        model.addNote("Tests run with swift test.")
        let saving = try #require(NoteProposalModel(.saveNote(projectPath: A.path, text: "Tests run with swift test."), projectPath: A.path))
        #expect(page.noteBlock(saving.text) == .saving)
        render(NoteCard(model: model, messageId: Fixtures.id(2), proposal: saving), size: CGSize(width: 520, height: 200))
    }

    @Test func aModelChangeNamesWhatItKnowsOfTheSession() {
        let model = SessionControlFixtures.model(sent: SentMessages())
        #expect(SessionControlCard.symbol(.resume) == "play.circle")
        // A session no longer listed: only the proposed model, by its id when the catalog lacks it.
        #expect(SessionControlCard.modelChange("gpt-unknown", nil, of: nil, in: model) == "Model → gpt-unknown")
        // A session whose effort is not known yet: "default".
        let working = model.sessions.first { $0.id == SessionControlFixtures.working }
        #expect(SessionControlCard.modelChange(nil, "low", of: working, in: model) == "Effort default → low")
    }

    @Test func aRefusedUseIsDrawnAsRefused() {
        let brief = A.brief("Step")
        let message = A.message(1, .startBrief(brief))
        let (model, _) = A.page([message])
        let row = GrantActivity(kind: .used, at: Fixtures.now, grant: GrantUITests.grant(), proposalId: UUID(), outcome: .refused)
        #expect(GrantWords.outcome(.refused) != nil)
        render(ActivityRow(model: model, row: row), size: CGSize(width: 560, height: 40))
    }

    @Test func aProjectsNoteSaysSoAndAnotherCardsSheetIsNotThisOnes() throws {
        let note = A.message(6, .saveNote(projectPath: A.path, text: "Tests run with swift test.", kind: .fact, reason: nil, scope: .project))
        let first = A.message(7, .startBrief(A.brief("One")))
        let second = A.message(8, .startBrief(A.brief("Two")))
        let (model, _) = A.page([note, first, second])
        guard case .note(let proposed) = try kind(model, note), case .brief(let brief) = try kind(model, second) else {
            Issue.record("expected a note and a brief")
            return
        }
        #expect(!proposed.isGlobal)
        render(AssistantCard(model: model, messageId: note.id, kind: .note(proposed), surface: .project))
        // The first card's sheet is open: the second card shows none.
        model.openBriefSheet(try #require(model.proposalRecord(messageId: first.id)).id)
        #expect(model.assistantCards.briefSheet != nil)
        let other = BriefCard(model: model, record: model.proposalRecord(messageId: second.id), brief: brief, surface: .project)
        #expect(other.sheet.wrappedValue == nil)
    }

    @Test func thePanelDrawsAnAssistantCardOfItsThread() throws {
        let message = ThreadMessage(
            id: Fixtures.id(960), projectPath: ThreadMessage.globalThread, role: .supervisor, body: "A plan.", at: Fixtures.ago(30),
            ideaId: nil, action: .savePlan(SupervisorCardTests.longPlan(steps: 2)))
        let model = Models.supervisorPanel(thread: [message])
        model.apply(hostFeatures: [.supervisorAssistant])
        model.apply(.proposalUpdated(A.record(message)))
        #expect(model.assistantCard(messageId: message.id, action: message.action) != nil)
        render(SupervisorPanel(model: model, panel: model.supervisorPanel), size: CGSize(width: 420, height: 900))
    }
}
