import Foundation
import MCProtocol
import SnapshotTesting
import SwiftUI
import Testing
@testable import MCUI

/// S1: the v2 proposal cards, inert until their tasks give them a button.
extension ProjectFixtures {
    @MainActor static func actionMessages(session: String, decision: UUID) -> [ThreadMessage] {
        [
            LogoFixtures.proposal(13, .saveNote(projectPath: path, text: "We release on Fridays; never propose a deploy session on other days.")),
            LogoFixtures.proposal(14, .sessionControl(
                sessionId: session, control: .interrupt, reason: "It has been retrying the same failing test.")),
            LogoFixtures.proposal(15, .sessionControl(
                sessionId: session, control: .compact(instructions: "Keep the migration plan and the failing test names."), reason: "")),
            LogoFixtures.proposal(16, .sessionControl(
                sessionId: "ghost", control: .setModel(model: "opus", effort: "high"), reason: "The task needs more care.")),
            LogoFixtures.proposal(17, .sessionControl(sessionId: session, control: .stopTask(id: "task-7"), reason: "")),
            LogoFixtures.proposal(18, .sessionControl(sessionId: session, control: .resume, reason: "")),
            LogoFixtures.proposal(19, .reviewDecision(decisionId: decision, suggestion: .deny, reason: "It deletes the build cache outside the project.")),
            LogoFixtures.proposal(20, .reviewDecision(decisionId: Fixtures.id(999), suggestion: nil, reason: "")),
        ]
    }
}

@MainActor
struct ActionCardViewTests {
    typealias F = ProjectFixtures

    func proposals(_ action: ThreadAction) -> ActionProposals {
        ActionProposals(action, projectPath: F.path)
    }

    @Test func thePanelShowsOnlyPanelActions() {
        let git = proposals(.gitAction(target: .project(path: F.path), action: .push))
        let note = proposals(.saveNote(projectPath: F.path, text: "n"))
        let control = proposals(.sessionControl(sessionId: "s", control: .interrupt, reason: ""))
        let review = proposals(.reviewDecision(decisionId: Fixtures.id(1), suggestion: nil, reason: ""))
        #expect(ThreadActionCards.kinds(git, surface: .panel).isEmpty)
        #expect(ThreadActionCards.kinds(note, surface: .panel).isEmpty)
        #expect(ThreadActionCards.kinds(control, surface: .panel) == [.sessionControl])
        #expect(ThreadActionCards.kinds(review, surface: .panel) == [.decisionReview])
        #expect(ThreadActionCards.kinds(git, surface: .project) == [.gitAction])
        #expect(ThreadActionCards.kinds(note, surface: .project) == [.note])
        #expect(ThreadActionCards.kinds(control, surface: .project) == [.sessionControl])
        #expect(ThreadActionCards.kinds(review, surface: .project) == [.decisionReview])
        #expect(ThreadActionCards.kinds(proposals(.unknown), surface: .project).isEmpty)
    }

    @Test func theCardsNameWhatTheyWouldDo() {
        let model = Models.typical()
        let session = Fixtures.sessions[0]
        #expect(GitActionCard.actionLabel(.push) == "push")
        #expect(GitActionCard.actionLabel(.createDraftPR) == "draft pull request")
        #expect(GitActionCard.actionLabel(.removeWorktree) == "remove worktree")
        #expect(GitActionCard.targetLabel(.project(path: F.path), in: model) == "Project: mission-control")
        #expect(GitActionCard.targetLabel(.session(id: session.id), in: model) == "Session: " + SessionRowModel(session).name)
        #expect(GitActionCard.targetLabel(.session(id: "ghost"), in: model) == "Session: session ended")
        #expect(SessionControlCard.title(.interrupt) == "Proposed: interrupt")
        #expect(SessionControlCard.title(.compact(instructions: nil)) == "Proposed: compact")
        #expect(SessionControlCard.title(.setModel(model: nil, effort: nil)) == "Proposed: change model")
        #expect(SessionControlCard.title(.stopTask(id: "t")) == "Proposed: stop a task")
        #expect(SessionControlCard.title(.resume) == "Proposed: resume")
        func detail(_ control: SessionControl, _ id: String = "ghost") -> String? {
            SessionControlProposalModel(.sessionControl(sessionId: id, control: control, reason: "")).flatMap {
                SessionControlCard.detail($0, in: model)
            }
        }
        #expect(detail(.setModel(model: "opus", effort: "high")) == "Model → opus · effort → high")
        #expect(detail(.setModel(model: nil, effort: "low")) == "Effort → low")
        #expect(detail(.setModel(model: "sonnet", effort: nil)) == "Model → sonnet")
        #expect(detail(.stopTask(id: "task-7")) == "Background task task-7")
        #expect(detail(.interrupt, session.id) == nil)
        #expect(detail(.resume, session.id)?.hasPrefix("Last active ") == true)
        #expect(detail(.compact(instructions: "x"), session.id) == nil)
        #expect(SessionControlCard.session("ghost", in: model) == "Session ended")
        #expect(SessionControlCard.session(session.id, in: model).hasPrefix("Session “"))
        #expect(DecisionReviewCard.suggestion(.allow) == "Supervisor suggests: approve")
        #expect(DecisionReviewCard.suggestion(.deny) == "Supervisor suggests: deny")
        let pending = Fixtures.decisions[0]
        #expect(DecisionReviewCard.request(pending.id, in: model).hasPrefix(pending.toolName + " · "))
        #expect(DecisionReviewCard.request(Fixtures.id(999), in: model) == "This request is no longer listed")
        // A request whose session is no longer listed says so.
        let orphan = Fixtures.decision(42, session: "ghost", headline: "Push", detail: "git push", age: 10)
        model.apply(.event(seq: 90, .snapshot(sessions: Fixtures.sessions, pending: [orphan])))
        #expect(DecisionReviewCard.request(orphan.id, in: model) == "Bash · Session “session ended”")
    }

    /// "Show all" only opens text: it never sends, and an inert card has nothing to send.
    @Test func showAllSendsNothing() throws {
        let model = Models.projectPage()
        let sent = SentMessages()
        model.onSend = { sent.record($0) }
        let long = String(repeating: "line\n", count: 40)
        let reply = try #require(ReplyProposalModel(.replyToSession(sessionId: "s", text: long)))
        ReplyProposalCard(model: model, messageId: Fixtures.id(1), proposal: reply).expand()
        let start = try #require(SessionProposalModel(.startSession(ideaId: nil, prompt: long)))
        ProposalCard(model: model, messageId: Fixtures.id(2), proposal: start, ideaTitle: nil).expand()
        NoteCard(model: model, messageId: Fixtures.id(3), proposal: try #require(NoteProposalModel(.saveNote(projectPath: F.path, text: long), projectPath: F.path))).expand()
        for control in [SessionControl.compact(instructions: long), .interrupt] {
            let proposal = try #require(SessionControlProposalModel(.sessionControl(sessionId: "s", control: control, reason: "")))
            SessionControlCard(model: model, messageId: Fixtures.id(4), proposal: proposal).expand()
        }
        #expect(sent.all.isEmpty)
    }
}

/// The four cards in a project thread and in the panel, and a long reply before "Show all". The note and
/// session cards are inert; the review card holds the Inbox's own card.
@MainActor
@Suite(.serialized, .snapshots(record: .missing))
struct ActionCardSnapshotTests {
    typealias F = ProjectFixtures

    @Test func eachCardShowsItsFactsAndTheReviewCardItsRequest() throws {
        let model = Models.projectPage(state: F.state(ideas: [], thread: []))
        let session = try #require(model.projectPageSessions.first).id
        let messages = F.actionMessages(session: session, decision: Fixtures.decisions[0].id)
        messages.forEach { model.apply(.threadMessage($0)) }
        let page = try #require(model.projectPage)
        let view = Canvas(alignment: .top) {
            VStack(spacing: 12) {
                ForEach(page.thread) { message in
                    ThreadActionCards(model: model, messageId: message.id, proposals: message.actions, surface: .project)
                }
            }
            .frame(width: 520)
        }
        assertAppearances(of: view, size: CGSize(width: 580, height: 1_500), named: "action-cards")
    }

    @Test func theThreadAndThePanelShowTheirCards() throws {
        let model = Models.projectPage(state: F.state(ideas: [], thread: [
            LogoFixtures.proposal(31, .saveNote(projectPath: F.path, text: "Fridays only.")),
        ]))
        let thread = Canvas(alignment: .top) {
            ProjectThreadView(model: model, page: model.projectPage!).frame(width: 620)
        }
        assertAppearances(of: thread, size: CGSize(width: 680, height: 360), named: "action-cards-thread")

        let action = ThreadAction.sessionControl(sessionId: Fixtures.sessions[0].id, control: .interrupt, reason: "Stuck on a test.")
        let messages = [action, .saveNote(projectPath: ThreadMessage.globalThread, text: "Not in the panel.")].enumerated().map {
            ThreadMessage(
                id: Fixtures.id(500 + $0.offset), projectPath: ThreadMessage.globalThread, role: .supervisor, body: "Here.",
                at: Fixtures.ago(30), ideaId: nil, action: $0.element)
        }
        let panel = Models.supervisorPanel(thread: messages)
        panel.show(.dashboard)
        let window = RootView(model: panel, terminalHost: nil, sidebar: SidebarLayout(isPinned: true))
        assertAppearances(of: window, size: SnapshotSize.window, named: "action-cards-panel")
    }

    /// A reply the sanitizer had to cut inside a Character: shown, with why it can't be sent.
    @Test func aCutReplyIsShownButNeverSent() throws {
        let model = Models.projectPage(state: F.state(ideas: [], thread: []))
        let session = try #require(model.projectPageSessions.first).id
        let message = LogoFixtures.proposal(41, .replyToSession(sessionId: session, text: "ok\na" + String(repeating: "\u{0903}", count: 40)))
        model.apply(.threadMessage(message))
        let proposal = try #require(model.projectPage?.replyProposal(message.id))
        #expect(!proposal.intact)
        let view = Canvas(alignment: .top) {
            ReplyProposalCard(model: model, messageId: message.id, proposal: proposal).frame(width: 520)
        }
        assertAppearances(of: view, size: CGSize(width: 580, height: 260), named: "cut-reply")
    }

    @Test func aLongReplyWaitsForShowAll() throws {
        let model = Models.projectPage(state: F.state(ideas: [], thread: []))
        let session = try #require(model.projectPageSessions.first).id
        let lines = (1...40).map { "Step \($0): keep going." }.joined(separator: "\n")
        let message = LogoFixtures.proposal(40, .replyToSession(sessionId: session, text: lines))
        model.apply(.threadMessage(message))
        let proposal = try #require(model.projectPage?.replyProposal(message.id))
        let view = Canvas(alignment: .top) {
            VStack(spacing: 12) {
                ReplyProposalCard(model: model, messageId: message.id, proposal: proposal)
                ExpandableText(gate: FullTextGate(String(repeating: "x", count: 700)), help: "", expand: {})
                ExpandableText(gate: FullTextGate("Step 1\nStep 2"), help: "", expand: {})
            }
            .frame(width: 520)
        }
        assertAppearances(of: view, size: CGSize(width: 580, height: 560), named: "full-text-gate")
    }
}
