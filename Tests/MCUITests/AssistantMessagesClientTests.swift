import Foundation
import MCProtocol
import Testing
@testable import MCUI

/// A5: this client has no assistant views yet. The assistant's host messages change nothing,
/// and a brief's draft opens like any other draft.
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

    @Test func aBriefsDraftOpensLikeAnyDraft() {
        let model = Models.typical()
        let path = ProjectFixtures.path
        let brief = SessionBrief(
            title: "Plan", prompt: "Write the plan", workflow: .plan, agent: nil, model: nil, effort: nil, mode: .plan,
            isolation: .sameCheckout, stepId: nil)
        model.apply(.newSessionDraft(projectPath: path, prompt: "Write the plan", brief: brief, origin: StartOrigin(proposal: UUID())))
        #expect(model.isComposingSession)
        #expect(model.newSessionPrompt == "Write the plan")
    }
}
