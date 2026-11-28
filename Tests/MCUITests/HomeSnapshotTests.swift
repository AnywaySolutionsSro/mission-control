import AppKit
import MCProtocol
import SnapshotTesting
import SwiftUI
import Testing
@testable import MCUI

/// Home in dark and light: populated (the supervisor docked, its thread answered), empty,
/// and in a narrow window where the dock collapses to the edge tab.
@MainActor
@Suite(.snapshots(record: .missing))
struct HomeSnapshotTests {
    static let narrow = CGSize(width: 1_040, height: 800)

    static func window(_ model: AppModel) -> RootView {
        RootView(model: model, terminalHost: HostAddress("studio.local"))
    }

    static func populated() -> AppModel {
        let model = Models.home(.warning)
        model.apply(.event(seq: 40, .decisionCreated(QuestionUIFixtures.record(90, QuestionUIFixtures.restore, session: "s-9b10"))))
        model.openLiveView(sessionId: "s-9b10")
        model.apply(.timeline(sessionId: "s-9b10", items: TimelineFixtures.withPlan, reset: true))
        model.show(.home)
        model.apply(.supervisorThread(SupervisorPanelFixtures.thread))
        // Git facts for two projects: one ahead and behind, one in sync.
        model.git.apply(.gitInfo(GitFixtures.info(.project(path: "/Users/me/code/atelier"), branch: "main", worktree: nil)))
        model.git.apply(.gitInfo(GitInfo(
            target: .project(path: "/Users/me/code/billing-api"), branch: "release", headSha: "1", upstream: nil, ahead: 0,
            behind: 0, changedFiles: 0, commits: [], pullRequest: nil, checks: [], github: .available, githubProblem: nil,
            worktreePath: nil, keptWorktrees: [], problem: nil, refreshedAt: Fixtures.now)))
        return model
    }

    @Test func homePopulated() {
        assertAppearances(of: Self.window(Self.populated()), size: SnapshotSize.window, named: "home-populated")
    }

    /// A tall window: everything below "Needs you" too (sessions, usage, projects).
    @Test func homePopulatedFullPage() {
        assertAppearances(of: Self.window(Self.populated()), size: CGSize(width: 1_280, height: 2_000), named: "home-full")
    }

    @Test func homeEmpty() {
        let model = Models.empty()
        model.show(.home)
        assertAppearances(of: Self.window(model), size: SnapshotSize.window, named: "home-empty")
    }

    @Test func homeNarrow() {
        assertAppearances(of: Self.window(Self.populated()), size: Self.narrow, named: "home-narrow")
    }

    /// Not set up: the dock says where to set it up.
    @Test func homeSupervisorNotConfigured() {
        let model = Models.home(.normal)
        model.apply(.supervisorBudget(ProjectFixtures.budget(.notConfigured)))
        assertAppearances(of: Self.window(model), size: SnapshotSize.window, named: "home-not-configured")
    }

    /// The slots other packages fill: a project's logo and a housekeeping card render.
    @Test func logoAndHousekeepingSlotsRender() {
        let model = Self.populated()
        let view = HomeView(
            model: model, hostLabel: "studio.local", logo: { $0.hasSuffix("atelier") ? Image(systemName: "star") : nil },
            housekeeping: AnyView(DashboardCard(title: "Housekeeping", note: nil) { Text(verbatim: "1.2 GB") }))
        let controller = NSHostingController(rootView: view.frame(width: 1_200, height: 800))
        #expect(renderPNG(controller, size: CGSize(width: 1_200, height: 800)) != nil)
    }

    /// Replying to a card on Home, and a search that matches no session.
    @Test func replyingAndNoMatchesRender() {
        let replying = Self.populated()
        replying.beginReply()
        #expect(replying.isReplying)
        let searching = Models.home()
        searching.query = "no such session"
        for model in [replying, searching] {
            let controller = NSHostingController(rootView: Self.window(model).frame(width: 1_280, height: 1_700))
            #expect(renderPNG(controller, size: CGSize(width: 1_280, height: 1_700)) != nil)
        }
    }
}
