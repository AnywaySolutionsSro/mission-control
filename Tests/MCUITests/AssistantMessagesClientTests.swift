import Foundation
import MCProtocol
import Testing
@testable import MCUI

/// A5, as A6 left it: the assistant's host messages change nothing outside the board and the
/// cards, and a brief's draft this client did not ask for opens nothing.
@MainActor
struct AssistantMessagesClientTests {
    @Test func theAssistantsMessagesChangeNothingHere() {
        let model = Models.typical()
        let sent = SentMessages()
        model.onSend = { sent.record($0) }
        let id = UUID()
        let goal = GoalWithSteps(
            goal: Goal(id: id, title: "Ship", projectPath: nil, status: .active, follows: false, createdAt: Date(timeIntervalSince1970: 0)),
            steps: [])
        let proposal = SupervisorProposal(id: id, messageId: id, action: .retireNote(noteId: id, reason: "old", replacement: nil), state: .open)
        let before = model.sessions
        for message: ServerMessage in [.boardState([goal]), .goalUpdated(goal), .goalRemoved(id), .proposalUpdated(proposal), .globalNotes([])] {
            model.apply(message)
        }
        #expect(model.sessions == before)
        #expect(!model.isComposingSession)
        #expect(sent.all.isEmpty)
    }

    @Test func aBriefsDraftThisClientDidNotAskForOpensNothing() {
        let model = Models.typical()
        let path = ProjectFixtures.path
        let brief = SessionBrief(
            title: "Plan", prompt: "Write the plan", workflow: .plan, agent: nil, model: nil, effort: nil, mode: .plan,
            isolation: .sameCheckout, stepId: nil)
        model.apply(.newSessionDraft(projectPath: path, prompt: "Write the plan", brief: brief, origin: StartOrigin(proposal: UUID())))
        #expect(!model.isComposingSession)
        // A plain draft still opens the sheet.
        model.apply(.newSessionDraft(projectPath: path, prompt: "Write the plan"))
        #expect(model.isComposingSession && model.newSessionPrompt == "Write the plan")
    }
}
