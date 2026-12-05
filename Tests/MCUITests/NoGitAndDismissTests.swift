import AppKit
import MCProtocol
import SnapshotTesting
import SwiftUI
import Testing
@testable import MCUI

/// W4-ROOTS fix wave: a project folder without git (tagged, its git features withheld with
/// a reason), New Session's empty state, and dismissing a supervisor proposal.
@MainActor
@Suite(.serialized, .snapshots(record: .missing))
struct NoGitAndDismissTests {
    typealias F = ProjectFixtures
    static let sheet = CGSize(width: 620, height: 720)
    static let cad = "/Users/me/cad/anvil"
    let sent = SentMessages()

    /// A model whose projects include a folder without git.
    private func model() -> AppModel {
        let model = AgentFixtures.model()
        let sent = sent
        model.onSend = { sent.record($0) }
        model.apply(.projects(Fixtures.projects + [ProjectInfo(name: "anvil", path: Self.cad, hasGit: false)]))
        return model
    }

    @Test func newSessionTagsAProjectWithoutGitAndOffersNoWorktree() {
        let model = model()
        model.beginNewSession()
        model.chooseProject(Self.cad)
        model.goToNewSessionStep(.project) // the list, with the tag
        assertAppearances(of: NewSessionSheet(model: model), size: Self.sheet, named: "new-session-no-git")
        model.git.separateWorktree = true
        model.toggleNewSessionOptions()
        #expect(!model.newSessionOptionsSummary.contains("worktree"))
        // The Options have no worktree switch for it.
        #expect(renderPNG(NSHostingController(rootView: NewSessionSheet(model: model)), size: Self.sheet) != nil)
        model.goToNewSessionStep(.prompt)
        model.submitNewSession()
        #expect(sent.all.contains { message in
            if case .startSession(Self.cad, _, _, _, _, _, let isolation, _, _, _) = message { return isolation == nil }
            return false
        })
    }

    @Test func newSessionWithoutProjectsOffersToAddASource() {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.apply(.connected)
        model.beginNewSession()
        #expect(renderPNG(NSHostingController(rootView: NewSessionSheet(model: model)), size: Self.sheet) != nil)
        model.apply(.projects([]))
        #expect(model.hasProjectList)
        assertAppearances(of: NewSessionSheet(model: model), size: Self.sheet, named: "new-session-no-projects")
    }

    @Test func gitFeaturesAreWithheldWithAReason() {
        let model = model()
        #expect(!model.isGitProject(Self.cad) && model.isGitProject(F.path) && model.isGitProject("/unknown"))
        model.apply(.event(seq: 5, .sessionUpdated(SessionInfo(
            id: "s-cad", name: "anvil-1", projectPath: Self.cad, status: .working, lastActivity: Fixtures.now, task: nil))))
        model.openReview(sessionId: "s-cad")
        #expect(model.review == nil && model.toast?.message == AppModel.reviewNeedsGit)
        #expect(renderPNG(NSHostingController(rootView: SessionGitChipFace(model: model, sessionId: "s-cad", projectPath: Self.cad)),
                          size: SnapshotSize.card) != nil)
        #expect(renderPNG(NSHostingController(rootView: NoGitCard()), size: SnapshotSize.card) != nil)
        let page = Models.projectPage()
        page.apply(.projects([ProjectInfo(name: "mission-control", path: F.path, hasGit: false)]))
        #expect(renderPNG(NSHostingController(rootView: ProjectPageSnapshotTests.window(page)), size: SnapshotSize.window) != nil)
    }

    // MARK: Dismissing a proposal

    @Test func aDismissedProposalCollapsesAndNeverStarts() {
        // The proposal to dismiss first, then one still startable (with its Dismiss).
        let thread = [F.proposal(3, prompt: "Write the weekly digest.", idea: nil, age: 200), F.proposal(1, idea: nil)]
        let model = Models.projectPage(state: F.state(ideas: [], thread: thread))
        let sent = sent
        model.onSend = { sent.record($0) }
        let target = StartTarget.message(Fixtures.id(203))
        StartSessionButton(model: model, target: target, help: "", canStart: true).dismiss()
        StartSessionButton(model: model, target: .idea(Fixtures.id(103)), help: "", canStart: true).dismiss() // ideas have their own
        #expect(sent.all == [.dismissProposal(messageId: Fixtures.id(203), projectPath: F.path)])
        model.apply(.threadMessage(F.proposal(3, prompt: "Write the weekly digest.", idea: nil, age: 200)
            .with(started: .dismissal(at: Fixtures.ago(5)))))
        #expect(model.startState(target) == .dismissed)
        model.startShown(target, mode: .rules)
        #expect(!sent.all.contains { if case .startSession = $0 { true } else { false } })
        assertAppearances(of: ProjectPageSnapshotTests.window(model), size: SnapshotSize.window, named: "project-thread-dismissed")
        model.apply(ConnectionState.reconnecting(attempt: 1))
        model.dismissProposal(Fixtures.id(201))
        #expect(sent.all.filter { if case .dismissProposal = $0 { true } else { false } }.count == 1)
    }
}
