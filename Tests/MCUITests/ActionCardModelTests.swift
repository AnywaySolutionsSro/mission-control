import Foundation
import MCProtocol
import Testing
@testable import MCUI

/// S1: the models of the four v2 proposal cards, sanitized once and nil for what they cannot show.
struct ActionCardModelTests {
    typealias F = ProjectFixtures
    let decisionId = Fixtures.id(77)

    @Test func modelsAreNilForOtherActionsAndEmptyPayloads() {
        #expect(NoteProposalModel(.saveNote(projectPath: "/a", text: "x"), projectPath: "/b") == nil)
        #expect(NoteProposalModel(.saveNote(projectPath: "/a", text: " \n"), projectPath: "/a") == nil)
        #expect(NoteProposalModel(.saveNote(projectPath: "/a", text: "\u{1B}[2J\u{202E}"), projectPath: "/a") == nil)
        #expect(SessionControlProposalModel(.cleanUp(items: [])) == nil)
        #expect(GitActionProposalModel(.saveNote(projectPath: "/a", text: "x")) == nil)
        #expect(DecisionReviewProposalModel(.unknown) == nil)
        #expect(NoteProposalModel(.unknown, projectPath: "/a") == nil)
        // A model change that changes nothing is no proposal.
        #expect(SessionControlProposalModel(.sessionControl(sessionId: "s", control: .setModel(model: nil, effort: nil), reason: "")) == nil)
    }

    @Test func hiddenScalarsNeverReachACard() throws {
        let review = DecisionReviewProposalModel(.reviewDecision(decisionId: decisionId, suggestion: .deny, reason: "a\u{202E}b"))
        #expect(review?.reason == "ab")
        #expect(review?.suggestion == .deny && review?.decisionId == decisionId)
        let note = try #require(NoteProposalModel(.saveNote(projectPath: "/a", text: "We \u{1B}[31mrelease\u{200B} on Fridays.\u{2066}"), projectPath: "/a"))
        #expect(note.text == "We release on Fridays." && note.projectPath == "/a")
        let control = try #require(SessionControlProposalModel(.sessionControl(
            sessionId: "s-1", control: .compact(instructions: "Keep \u{202E}the plan\u{1B}[0m."), reason: "Context is \u{200F}full.")))
        #expect(control.control == .compact(instructions: "Keep the plan."))
        #expect(control.reason == "Context is full.")
    }

    @Test func reasonsAreCutTo300BytesAndNotesToTheirLimit() throws {
        let thai = String(repeating: "ก", count: 400) // 1 200 bytes
        let review = try #require(DecisionReviewProposalModel(.reviewDecision(decisionId: decisionId, suggestion: nil, reason: thai)))
        #expect(review.reason.utf8.count <= ActionCardLimits.reasonBytes)
        #expect(review.reason.hasSuffix("…") && review.reason.count == 100)
        #expect(review.suggestion == nil)
        let note = try #require(NoteProposalModel(.saveNote(projectPath: "/a", text: String(repeating: "क्षि", count: 60)), projectPath: "/a"))
        #expect(note.text.utf8.count <= SupervisorNoteLimits.maxBytes)
        #expect(note.text.dropLast().allSatisfy { String($0) == "क्षि" } && note.text.hasSuffix("…"))
        // Exactly at the limit: nothing is cut.
        let exact = String(repeating: "x", count: SupervisorNoteLimits.maxBytes)
        #expect(NoteProposalModel(.saveNote(projectPath: "/a", text: exact), projectPath: "/a")?.text == exact)
        let over = try #require(NoteProposalModel(.saveNote(projectPath: "/a", text: exact + "y"), projectPath: "/a"))
        #expect(over.text.utf8.count <= SupervisorNoteLimits.maxBytes && over.text.hasSuffix("…"))
        let reason = String(repeating: "r", count: ActionCardLimits.reasonBytes)
        #expect(DecisionReviewProposalModel(.reviewDecision(decisionId: decisionId, suggestion: .allow, reason: reason))?.reason == reason)
    }

    @Test func gitActionsKeepAValidTarget() throws {
        let push = try #require(GitActionProposalModel(.gitAction(target: .project(path: F.path), action: .push)))
        #expect(push.target == .project(path: F.path) && push.action == .push)
        #expect(GitActionProposalModel(.gitAction(target: .session(id: "s-1"), action: .createDraftPR))?.action == .createDraftPR)
        for target in [
            GitTarget.session(id: ""), .session(id: String(repeating: "a", count: 129)), .session(id: "a\u{202E}b"),
            .session(id: "a b\n"), .project(path: ""), .project(path: "/a\u{1B}[2J"), .project(path: "/" + String(repeating: "p", count: 4_096)),
        ] {
            #expect(GitActionProposalModel(.gitAction(target: target, action: .removeWorktree)) == nil, "\(target)")
        }
        #expect(GitActionProposalModel(.gitAction(target: .session(id: String(repeating: "a", count: 128)), action: .push)) != nil)
    }

    @Test func sessionControlsAreCheckedAndCleaned() throws {
        func model(_ control: SessionControl, id: String = "s-1") -> SessionControlProposalModel? {
            SessionControlProposalModel(.sessionControl(sessionId: id, control: control, reason: "why"))
        }
        #expect(model(.interrupt)?.control == .interrupt)
        #expect(model(.resume)?.control == .resume)
        #expect(model(.interrupt)?.sessionId == "s-1")
        #expect(model(.compact(instructions: nil))?.control == .compact(instructions: nil))
        #expect(model(.compact(instructions: " \n\u{202E}"))?.control == .compact(instructions: nil))
        #expect(model(.setModel(model: "opus", effort: nil))?.control == .setModel(model: "opus", effort: nil))
        #expect(model(.setModel(model: nil, effort: "high"))?.control == .setModel(model: nil, effort: "high"))
        #expect(model(.stopTask(id: "task-1"))?.control == .stopTask(id: "task-1"))
        // Values that sanitizing would change are refused, not rewritten.
        #expect(model(.setModel(model: "op\u{202E}us", effort: nil)) == nil)
        #expect(model(.setModel(model: "opus", effort: "")) == nil)
        #expect(model(.stopTask(id: "")) == nil)
        #expect(model(.stopTask(id: "-- \u{1B}[2J")) == nil)
        #expect(model(.interrupt, id: "") == nil)
        #expect(model(.interrupt, id: String(repeating: "s", count: 129)) == nil)
    }

    @Test func proposalsComeOnlyFromTheirOwnAction() {
        let none = ActionProposals(nil, projectPath: F.path)
        #expect(none == ActionProposals(.unknown, projectPath: F.path))
        #expect(none.gitAction == nil && none.note == nil && none.sessionControl == nil && none.decisionReview == nil)
        #expect(ActionProposals(.gitAction(target: .project(path: F.path), action: .push), projectPath: F.path).gitAction != nil)
        let note = ActionProposals(.saveNote(projectPath: F.path, text: "n"), projectPath: F.path)
        #expect(note.note != nil && note.gitAction == nil)
        #expect(ActionProposals(.saveNote(projectPath: F.other, text: "n"), projectPath: F.path).note == nil)
        #expect(ActionProposals(.sessionControl(sessionId: "s", control: .interrupt, reason: ""), projectPath: F.path).sessionControl != nil)
        #expect(ActionProposals(.reviewDecision(decisionId: decisionId, suggestion: nil, reason: ""), projectPath: F.path).decisionReview != nil)
    }

    @Test func onlyTheSupervisorsMessagesCarryActions() {
        let action = ThreadAction.sessionControl(sessionId: "s", control: .interrupt, reason: "stuck")
        let mine = ThreadMessage(
            id: Fixtures.id(1), projectPath: F.path, role: .supervisor, body: "b", at: Fixtures.now, ideaId: nil, action: action)
        let user = ThreadMessage(
            id: Fixtures.id(2), projectPath: F.path, role: .user, body: "b", at: Fixtures.now, ideaId: nil, action: action)
        #expect(ThreadBubbleModel(mine).actions.sessionControl != nil)
        #expect(ThreadBubbleModel(user).actions == ActionProposals(nil, projectPath: F.path))
        let global = ThreadMessage(
            id: Fixtures.id(3), projectPath: ThreadMessage.globalThread, role: .supervisor, body: "b", at: Fixtures.now, ideaId: nil,
            action: action)
        let globalUser = ThreadMessage(
            id: Fixtures.id(4), projectPath: ThreadMessage.globalThread, role: .user, body: "b", at: Fixtures.now, ideaId: nil,
            action: action)
        #expect(SupervisorBubbleModel(global).actions.sessionControl?.reason == "stuck")
        #expect(SupervisorBubbleModel(globalUser).actions.sessionControl == nil)
    }
}
