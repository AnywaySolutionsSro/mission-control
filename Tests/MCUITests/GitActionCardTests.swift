import Foundation
import MCProtocol
import SnapshotTesting
import SwiftUI
import Testing
@testable import MCUI

/// S6: a proposed git action. The card's click opens the Git sheet and asks the host for a
/// preview; only the confirmation sheet's Run sends the host's token.
@MainActor
struct GitActionCardTests {
    typealias F = ProjectFixtures
    static let kept = "00000000-0000-4000-8000-0000000000aa"

    let model = Models.projectPage(state: F.state(ideas: [], thread: []))
    let sent = SentMessages()

    init() {
        let sent = sent
        model.onSend = { sent.record($0) }
    }

    /// The message proposing `action` on `target`, applied to the page.
    func propose(_ n: Int, _ target: GitTarget, _ action: GitAction) -> UUID {
        let message = LogoFixtures.proposal(n, .gitAction(target: target, action: action))
        model.apply(.threadMessage(message))
        return message.id
    }

    func proposal(_ id: UUID) throws -> GitActionProposalModel {
        try #require(model.projectPage?.thread.first { $0.id == id }?.actions.gitAction)
    }

    func keepWorktree() {
        let kept = KeptWorktree(sessionId: Self.kept, branch: "mc/old-fix", path: "/w/old", changedFiles: 0, unmergedCommits: 2)
        model.apply(.gitInfo(GitFixtures.info(.project(path: F.path), kept: [kept])))
    }

    var sessionId: String {
        get throws { try #require(model.projectPageSessions.first).id }
    }

    @Test func theClickOpensTheGitSheetAndAsksForThePreviewAndNothingElse() throws {
        let id = propose(1, .project(path: F.path), .push)
        GitActionCard(model: model, messageId: id, proposal: try proposal(id)).review()
        #expect(sent.all == [.previewGitAction(target: .project(path: F.path), action: .push)])
        #expect(model.git.sheet?.target == .project(path: F.path))
        #expect(model.git.preview == nil)
    }

    @Test func aSessionsActionOpensThatSessionsGitSheet() throws {
        let session = try sessionId
        let id = propose(2, .session(id: session), .createDraftPR)
        model.reviewProposedGitAction(messageId: id)
        #expect(sent.all == [.previewGitAction(target: .session(id: session), action: .createDraftPR)])
        #expect(model.git.sheet?.target == .session(id: session))
    }

    /// A kept worktree is reviewed from the project's sheet, where the app lists it.
    @Test func aKeptWorktreeIsRemovedOnlyThroughThePreview() throws {
        let id = propose(3, .session(id: Self.kept), .removeWorktree)
        #expect(!model.canReviewGitAction(try proposal(id)))
        model.reviewProposedGitAction(messageId: id)
        #expect(sent.all.isEmpty && model.git.sheet == nil)
        keepWorktree()
        #expect(model.canReviewGitAction(try proposal(id)))
        model.reviewProposedGitAction(messageId: id)
        #expect(sent.all == [.previewGitAction(target: .session(id: Self.kept), action: .removeWorktree)])
        #expect(model.git.sheet?.target == .project(path: F.path))
    }

    @Test func noConfirmIsEverSentByTheCard() throws {
        let ids = [
            propose(4, .project(path: F.path), .push), propose(5, .session(id: try sessionId), .createDraftPR),
            propose(6, .session(id: Self.kept), .removeWorktree),
        ]
        keepWorktree()
        for id in ids {
            model.reviewProposedGitAction(messageId: id)
            // A second click while the sheet waits for its preview, or shows it, asks nothing.
            model.reviewProposedGitAction(messageId: id)
            model.apply(.gitActionPreview(GitFixtures.preview))
            model.reviewProposedGitAction(messageId: id)
            #expect(model.git.preview == GitFixtures.preview)
            model.git.cancelPreview()
            model.git.closeSheet()
        }
        #expect(sent.all.count == 3)
        #expect(sent.all.allSatisfy { if case .previewGitAction = $0 { true } else { false } })
    }

    /// A kept worktree's session has ended, so it may be known as gone: its removal is still
    /// previewed, from the card and from the Git panel's own row.
    @Test func aGoneSessionsKeptWorktreeCanStillBeRemoved() throws {
        let id = propose(15, .session(id: Self.kept), .removeWorktree)
        model.noteGone([Self.kept])
        keepWorktree()
        #expect(model.canReviewGitAction(try proposal(id)))
        model.reviewProposedGitAction(messageId: id)
        model.git.closeSheet()
        KeptWorktreeRow(model: model.git, kept: try #require(model.keptWorktree(Self.kept, of: F.path))).remove()
        let removal = ClientMessage.previewGitAction(target: .session(id: Self.kept), action: .removeWorktree)
        #expect(sent.all == [removal, removal])
        // A gone session's push is still held back.
        model.git.requestPreview(.push, for: .session(id: Self.kept))
        #expect(sent.all.count == 2)
    }

    @Test func theCardIsInertWhenDisconnectedOrTheSessionIsGone() throws {
        let project = propose(7, .project(path: F.path), .push)
        let ghost = propose(8, .session(id: "ghost"), .push)
        let elsewhere = propose(9, .project(path: "/Users/me/code/other"), .push)
        let session = try sessionId
        let live = propose(10, .session(id: session), .push)
        let projectProposal = try proposal(project)
        let ready = [projectProposal, try proposal(live)]
        #expect(ready.allSatisfy(model.canReviewGitAction))
        #expect(!model.canReviewGitAction(try proposal(ghost)))
        #expect(!model.canReviewGitAction(try proposal(elsewhere)))
        for id in [ghost, elsewhere, Fixtures.id(999)] {
            model.reviewProposedGitAction(messageId: id)
        }
        model.noteGone([session])
        #expect(!model.canReviewGitAction(try proposal(live)))
        model.reviewProposedGitAction(messageId: live)
        model.closeProjectPage()
        #expect(!model.canReviewGitAction(projectProposal))
        model.openProject(F.path)
        model.apply(.reconnecting(attempt: 1))
        #expect(!model.canReviewGitAction(projectProposal))
        model.reviewProposedGitAction(messageId: project)
        #expect(!sent.all.contains { if case .previewGitAction = $0 { true } else { false } })
        #expect(model.git.sheet == nil)
    }

    /// The card names the action, the branch the client knows, and the target: no command.
    @Test func theCardsFactsAreNamesNotCommands() throws {
        let session = try sessionId
        model.apply(.gitInfo(GitFixtures.info(.project(path: F.path), branch: "main")))
        let push = try proposal(propose(11, .project(path: F.path), .push))
        #expect(GitActionCard.headline(push, in: model) == "push · branch main")
        let pr = try proposal(propose(12, .session(id: session), .createDraftPR))
        #expect(GitActionCard.headline(pr, in: model) == "draft pull request")
        keepWorktree()
        let remove = try proposal(propose(13, .session(id: Self.kept), .removeWorktree))
        #expect(GitActionCard.headline(remove, in: model) == "remove worktree · branch mc/old-fix")
        #expect(GitActionCard.targetLabel(remove, in: model)
            == "Kept worktree of an ended session · No uncommitted changes · 2 unmerged")
        let unlisted = try proposal(propose(16, .session(id: "gone-kept"), .removeWorktree))
        #expect(GitActionCard.targetLabel(unlisted, in: model) == "Kept worktree of an ended session")
        #expect(GitActionCard.targetLabel(push, in: model) == "Project: mission-control")
        for text in [push, pr, remove].flatMap({ [GitActionCard.headline($0, in: model), GitActionCard.targetLabel($0, in: model)] }) {
            #expect(!text.contains("git ") && !text.contains("gh ") && !text.contains("--"))
        }
    }

    /// A branch name from the host is shown as plain text.
    @Test func aHostileBranchIsShownPlain() throws {
        model.apply(.gitInfo(GitFixtures.info(.project(path: F.path), branch: "fix\u{1B}[31m\u{202E}x")))
        let push = try proposal(propose(14, .project(path: F.path), .push))
        let headline = GitActionCard.headline(push, in: model)
        #expect(!headline.unicodeScalars.contains { $0 == "\u{1B}" || $0 == "\u{202E}" })
        #expect(headline.hasPrefix("push · branch fix"))
    }
}

@MainActor
@Suite(.serialized, .snapshots(record: .missing))
struct GitActionCardSnapshotTests {
    typealias F = ProjectFixtures

    @Test func theCardShowsTheActionAndTargetAndNoCommandText() throws {
        let model = Models.projectPage(state: F.state(ideas: [], thread: []))
        let kept = KeptWorktree(
            sessionId: GitActionCardTests.kept, branch: "mc/old-fix", path: "/w/old", changedFiles: 3, unmergedCommits: 2)
        model.apply(.gitInfo(GitFixtures.info(.project(path: F.path), branch: "mc/login-fix-1a2b3c4d", kept: [kept])))
        let session = try #require(model.projectPageSessions.first).id
        let messages = [
            LogoFixtures.proposal(21, .gitAction(target: .project(path: F.path), action: .push)),
            LogoFixtures.proposal(22, .gitAction(target: .session(id: session), action: .createDraftPR)),
            LogoFixtures.proposal(23, .gitAction(target: .session(id: "ghost"), action: .push)),
            LogoFixtures.proposal(24, .gitAction(target: .session(id: GitActionCardTests.kept), action: .removeWorktree)),
        ]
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
        assertAppearances(of: view, size: CGSize(width: 580, height: 560), named: "git-action-cards")
    }
}
