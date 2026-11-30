import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// A6 round 2: the start sheet (an edit is stored as a revision first, then started as that
/// revision, signed for its content), a batch proven once, the board's order and folds.
@MainActor
struct BriefStartTests {
    typealias A = AssistantFixtures

    func waitFor(_ count: Int, _ sent: SentMessages) async throws {
        for _ in 0..<200 where A.sentWithoutBoard(sent).count < count { try await Task.sleep(for: .milliseconds(5)) }
    }

    @Test(.timeLimit(.minutes(1))) func aBatchAsksForTouchIDOnceForItsOrderedList() async throws {
        let briefs = [A.brief("One"), A.brief("Two"), A.brief("Three")]
        let message = A.message(60, .startBriefs(briefs))
        let signer = FakePresenceSigner()
        let (model, sent) = A.page([message], signer: signer)
        let id = A.record(message).id
        model.toggleBatchRow(1, of: id)
        model.actOnCard(id)
        model.actOnCard(id)
        try await waitFor(1, sent)
        #expect(signer.signed == [.startBriefs(proposalId: id, rows: [0, 2], contents: [briefs[0], briefs[2]])])
        #expect(A.sentWithoutBoard(sent) == [.actOnProposal(id: id, selection: [0, 2])])
        for row in [2, 0] {
            model.apply(.newSessionDraft(projectPath: A.path, prompt: "", brief: briefs[row], origin: StartOrigin(proposal: id, brief: row)))
        }
        let starts = A.sentWithoutBoard(sent).dropFirst().compactMap { message -> (StartOrigin, PresenceProof)? in
            guard case .startSession(_, _, _, _, _, _, _, let proof?, let origin?, _) = message else { return nil }
            return (origin, proof)
        }
        // Two starts, one proof, each carrying the signed list; no second prompt.
        #expect(starts.map(\.0) == [StartOrigin(proposal: id, brief: 2, batch: [0, 2]), StartOrigin(proposal: id, brief: 0, batch: [0, 2])])
        #expect(Set(starts.map(\.1)).count == 1 && signer.signed.count == 1)
        #expect(model.availability(of: A.record(message)) == .ready)
    }

    @Test(.timeLimit(.minutes(1))) func aDeclinedBatchPromptSendsNothingAndAnOlderHostIsProvenPerStart() async throws {
        let briefs = [A.brief("One"), A.brief("Two")]
        let message = A.message(61, .startBriefs(briefs))
        let signer = FakePresenceSigner()
        signer.declines = true
        let (model, sent) = A.page([message], signer: signer)
        let id = A.record(message).id
        model.actOnCard(id)
        for _ in 0..<200 where model.availability(of: A.record(message)) != .ready { try await Task.sleep(for: .milliseconds(5)) }
        #expect(A.sentWithoutBoard(sent).isEmpty && model.availability(of: A.record(message)) == .ready)
        // A host without the edits: the act goes at once, each start is proven on its own.
        let (older, olderSent) = A.page([message], signer: FakePresenceSigner(), features: [.supervisorAssistant])
        older.actOnCard(id)
        #expect(A.sentWithoutBoard(olderSent) == [.actOnProposal(id: id)])
        #expect(!older.hostServesAssistantEdits && !BriefCard.offersEdit(A.record(message), in: older))
    }

    @Test(.timeLimit(.minutes(1))) func theSheetStartsAnUneditedBriefInOneStepAndAnEditedOneAsItsRevision() async throws {
        let brief = A.brief("Plan the adapter", prompt: "Plan the MCP adapter.", mode: .plan, isolation: .sameCheckout)
        let message = A.message(62, .startBrief(brief))
        let signer = FakePresenceSigner()
        let (model, sent) = A.page([message], signer: signer)
        let id = A.record(message).id
        #expect(BriefCard.offersEdit(A.record(message), in: model))
        // Unedited: Start is the card's own start.
        model.openBriefSheet(id)
        let opened = try #require(model.assistantCards.briefSheet)
        #expect(opened.original == brief && BriefSheet.editNote(opened) == "Unchanged: starts as proposed.")
        model.startBriefSheet()
        #expect(A.sentWithoutBoard(sent) == [.actOnProposal(id: id)] && model.assistantCards.briefSheet == nil)
        model.apply(.failure(HostError(.refused, message: "no", subject: HostErrorSubject(request: "actOnProposal", itemId: id.uuidString))))
        // Edited: the revision is sent; its draft starts it, signed for that content.
        model.openBriefSheet(id)
        var draft = try #require(model.assistantCards.briefSheet)
        draft.prompt = "Plan the MCP adapter, with a test plan."
        draft.mode = .rules
        model.updateBriefSheet(draft)
        let revised = try #require(draft.revised)
        #expect(BriefSheet.editNote(draft) == "Edited: the Studio checks it before it starts." && BriefSheet.refusal(draft) == nil)
        model.startBriefSheet()
        #expect(A.sentWithoutBoard(sent).last == .reviseBrief(proposalId: id, brief: 0, revised: revised))
        // A draft of another revision content, or of the proposal as it was, starts nothing.
        let next = StartOrigin(proposal: id, brief: 0, revision: 1)
        model.apply(.newSessionDraft(projectPath: A.path, prompt: "", brief: brief, origin: next))
        model.apply(.newSessionDraft(projectPath: A.path, prompt: "", brief: revised, origin: next))
        try await waitFor(3, sent)
        #expect(signer.signed == [.startBrief(proposalId: id, brief: 0, content: revised)])
        guard case .startSession(_, let prompt?, .rules?, _, _, _, _, _, next?, _)? = A.sentWithoutBoard(sent).last else {
            Issue.record("expected the revision's start")
            return
        }
        #expect(prompt == revised.prompt)
    }

    @Test func theSheetKeepsBadFieldsOpenAndClosesOnEscapeOrALostLink() throws {
        let brief = A.brief("Plan")
        let message = A.message(63, .startBrief(brief))
        let (model, sent) = A.page([message])
        let id = A.record(message).id
        model.openBriefSheet(UUID())
        #expect(model.assistantCards.briefSheet == nil)
        model.openBriefSheet(id)
        var draft = try #require(model.assistantCards.briefSheet)
        draft.title = ""
        model.updateBriefSheet(draft)
        #expect(BriefSheet.refusal(draft) != nil)
        model.startBriefSheet()
        #expect(model.assistantCards.briefSheet != nil && A.sentWithoutBoard(sent).isEmpty)
        // An update for another record is not taken.
        model.updateBriefSheet(BriefSheetDraft(proposalId: UUID(), brief: brief))
        #expect(model.assistantCards.briefSheet?.proposalId == id)
        model.closeBriefSheet()
        #expect(model.assistantCards.briefSheet == nil)
        model.openBriefSheet(id)
        model.apply(.reconnecting(attempt: 1))
        #expect(model.assistantCards.briefSheet == nil)
        // A record carried out elsewhere closes its sheet.
        model.apply(.connected)
        model.openBriefSheet(id)
        model.apply(.proposalUpdated(A.record(message, state: .done)))
        #expect(model.assistantCards.briefSheet == nil)
        #expect(BriefSheet.facts(BriefSheetDraft(proposalId: id, brief: brief)) == "implement · Claude · opus · high")
    }

    @Test func goalsMoveWithOptionArrowsAndFold() {
        let second = GoalWithSteps(goal: A.goal("Cut cold start", id: Fixtures.id(903)), steps: [A.step(8, goal: Fixtures.id(903))])
        let (model, sent) = A.page([], board: [A.plan, second])
        let optionUp = KeyInput(key: KeyEquivalent.upArrow.character, modifiers: .option)
        let optionDown = KeyInput(key: KeyEquivalent.downArrow.character, modifiers: .option)
        // A step selected: ⌥↑ moves nothing.
        model.takeBoard(row: A.plan.steps[0].id)
        _ = model.boardKey(optionUp)
        model.board.select(second.id)
        _ = model.boardKey(optionDown)
        #expect(A.sentWithoutBoard(sent).isEmpty)
        _ = model.boardKey(optionUp)
        #expect(model.board.shownGoals.map(\.id) == [second.id, A.goalId])
        #expect(A.sentWithoutBoard(sent) == [.orderGoals(ids: [second.id, A.goalId])])
        // Refused: the host's order again. Confirmed: nothing waits.
        model.apply(.failure(HostError(.refused, message: "no", subject: HostErrorSubject(request: "orderGoals", itemId: second.id.uuidString))))
        #expect(model.board.shownGoals.map(\.id) == [A.goalId, second.id])
        _ = model.boardKey(optionUp)
        model.apply(.goalsOrdered([second.id, A.goalId]))
        #expect(model.board.pending.isEmpty && model.board.confirmed.map(\.id) == [second.id, A.goalId])
        // ← folds the goal: its steps leave the walk, and a selected step hands over to its goal.
        model.board.select(A.plan.steps[1].id)
        _ = model.boardKey(KeyInput(key: KeyEquivalent.leftArrow.character, modifiers: []))
        #expect(model.board.collapsed == [A.goalId] && model.board.selection == A.goalId)
        #expect(!model.board.rowIds.contains(A.plan.steps[0].id) && BoardView.shownSteps(A.plan, in: model.board).isEmpty)
        _ = model.boardKey(.right)
        #expect(model.board.collapsed.isEmpty && BoardView.shownSteps(A.plan, in: model.board).count == 5)
        model.toggleCollapsed(A.goalId)
        model.toggleCollapsed(A.goalId)
        #expect(model.board.collapsed.isEmpty)
        #expect(GoalRow.foldHelp(folded: true).hasSuffix("(→)") && GoalRow.foldHelp(folded: false).hasSuffix("(←)"))
        // The row's chevron and Follow do what the keys do.
        let row = GoalRow(model: model, plan: second, isSelected: false, onTap: { _ in })
        row.fold()
        #expect(model.board.collapsed == [second.id])
        row.follow()
        #expect(A.sentWithoutBoard(sent).last == .followGoal(id: second.id, on: true))
        // An older host: no order is sent, nothing moves.
        let (older, olderSent) = A.page([], board: [A.plan, second], features: [.supervisorAssistant])
        older.moveGoal(second.id, by: -1)
        #expect(A.sentWithoutBoard(olderSent).isEmpty && older.board.shownGoals.map(\.id) == [A.goalId, second.id])
        #expect(BoardEdit.orderGoals([]).itemId != A.goalId)
    }

    @Test func theOverlayListsTheSupervisorsKeysWhereTheyWork() {
        let (model, _) = A.page([])
        let titles = ShortcutGroup.groups(of: model.activeShortcuts).map(\.title)
        #expect(titles.contains("Goals board") && titles.contains("Supervisor thread") && titles.contains("Proposal card"))
        let plain = Models.typical()
        #expect(!ShortcutGroup.groups(of: plain.activeShortcuts).map(\.title).contains("Goals board"))
        #expect(ShortcutGroup.title(for: .briefSheet) == "Brief sheet" && AssistantKeys.hint(for: .startBrief, in: .briefSheet) == "⌘↩")
    }
}
