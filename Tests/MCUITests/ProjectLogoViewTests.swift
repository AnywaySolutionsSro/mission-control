import AppKit
import MCProtocol
import SnapshotTesting
import SwiftUI
import Testing
@testable import MCUI

/// Logos and monograms where projects appear, the page's logo card and the confirmation
/// cards, in both appearances.
@MainActor
struct ProjectLogoViewTests {
    typealias F = ProjectFixtures

    /// Three projects with logos, the rest with monograms.
    func branded(_ model: AppModel = Models.typical()) -> AppModel {
        LogoFixtures.give(model, logosTo: [F.path, F.other, "/Users/me/code/docs-site"])
        return model
    }

    func sidebar(_ model: AppModel, pinned: Bool) -> some View {
        Sidebar(model: model, hostLabel: "studio.local", layout: SidebarLayout(isPinned: pinned))
            .padding(Metrics.windowInset)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.canvas)
    }

    // MARK: Sidebar

    /// Projects only: logo or monogram, name, the amber dot and the live count.
    @Test func theSidebarListsProjectsWithTheirLogos() {
        let model = branded()
        model.openProject(F.other)
        assertAppearances(of: sidebar(model, pinned: true), size: CGSize(width: 260, height: 760), named: "sidebar-projects")
    }

    /// Collapsed, the rail shows the logos, with the dot on the corner of one that needs you.
    @Test func theRailShowsLogos() {
        let model = branded()
        let rail = sidebar(model, pinned: false).environment(\.sidebarHoverPreview, [.project(F.path)])
        assertAppearances(of: rail, size: CGSize(width: 96, height: 760), named: "rail-logos")
    }

    // MARK: The project page

    @Test func theLogoCardInEveryState() throws {
        let plain = Models.projectPage()
        let searching = Models.projectPage()
        searching.findProjectLogos()
        let found = branded(Models.projectPage())
        found.findProjectLogos()
        found.apply(.projectLogoCandidates(projectPath: F.path, items: LogoFixtures.candidates))
        let nothing = Models.projectPage()
        nothing.findProjectLogos()
        nothing.apply(.projectLogoCandidates(projectPath: F.path, items: []))
        let offline = branded(Models.projectPage())
        offline.apply(.failed("no route"))
        let view = Canvas(alignment: .top) {
            HStack(alignment: .top, spacing: 16) {
                VStack(spacing: 12) {
                    ProjectLogoCard(model: plain, page: plain.projectPage!)
                    ProjectLogoCard(model: searching, page: searching.projectPage!)
                    ProjectLogoCard(model: offline, page: offline.projectPage!)
                }
                .frame(width: ProjectPage.leftWidth)
                VStack(spacing: 12) {
                    ProjectLogoCard(model: found, page: found.projectPage!)
                    ProjectLogoCard(model: nothing, page: nothing.projectPage!)
                }
                .frame(width: ProjectPage.leftWidth)
            }
        }
        assertAppearances(of: view, size: CGSize(width: 840, height: 520), named: "logo-card")
    }

    /// The whole page with a logo set, and the supervisor's proposals as cards in the thread.
    @Test func thePageWithALogoAndProposalsInTheThread() throws {
        let session = try #require(Models.projectPage().projectPageSessions.first)
        let thread = ProjectFixtures.thread + [
            LogoFixtures.proposal(
                1, .chooseProjectLogo(projectPath: F.path, candidates: LogoFixtures.candidates),
                body: "I found four images that could be the logo."),
            LogoFixtures.proposal(
                2, .replyToSession(sessionId: session.id, text: "Please rebase onto main and run the tests again."),
                body: "I can tell that session to rebase."),
        ]
        let model = branded(Models.projectPage(state: ProjectFixtures.state(ideas: [], thread: thread)))
        let page = RootView(model: model, terminalHost: nil, sidebar: SidebarLayout(isPinned: true))
        assertAppearances(of: page, size: SnapshotSize.window, named: "page-logo-proposals")
    }

    @Test func confirmationCardsBeforeAndAfterTheClick() throws {
        let model = branded(Models.projectPage())
        let page = try #require(model.projectPage)
        let session = try #require(model.projectPageSessions.first)
        let messages = [
            LogoFixtures.proposal(1, .chooseProjectLogo(projectPath: F.path, candidates: LogoFixtures.candidates)),
            LogoFixtures.proposal(2, .chooseProjectLogo(projectPath: F.path, candidates: Array(LogoFixtures.candidates.prefix(2)))),
            LogoFixtures.proposal(3, .replyToSession(sessionId: session.id, text: "Please rebase onto main and run the tests again.")),
            LogoFixtures.proposal(4, .replyToSession(sessionId: session.id, text: "Stop after the migration.")),
            LogoFixtures.proposal(5, .replyToSession(sessionId: "ghost", text: "Nobody is listening.")),
        ]
        messages.forEach { model.apply(.threadMessage($0)) }
        model.pickLogo(try #require(page.logoProposal(messages[1].id)).choices[0], from: .message(messages[1].id))
        model.sendProposedReply(messageId: messages[3].id)
        let view = Canvas(alignment: .top) {
            VStack(spacing: 12) {
                ForEach(messages) { message in
                    if let proposal = page.logoProposal(message.id) {
                        LogoProposalCard(model: model, messageId: message.id, proposal: proposal)
                    }
                    if let proposal = page.replyProposal(message.id) {
                        ReplyProposalCard(model: model, messageId: message.id, proposal: proposal)
                    }
                }
            }
            .frame(width: 520)
        }
        assertAppearances(of: view, size: CGSize(width: 580, height: 760), named: "confirmation-cards")
    }

    // MARK: Everywhere else a project is named

    /// Session rows and tiles, the approval card, the needs-you card, the session header and
    /// the panel's chip: a logo where the project has one, its monogram where it has not.
    @Test func badgesWhereverAProjectIsNamed() throws {
        let model = branded()
        model.show(.sessions)
        model.select(session: "s-7f3a")
        model.supervisorPanel.contextMode = .pinned(.session("s-7f3a"))
        let rows = model.sessionRows.prefix(3)
        let card = try #require(model.cards.first)
        let item = try #require((model.attention.others + model.attention.items).first)
        let view = Canvas(alignment: .top) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    ForEach(Fixtures.projects, id: \.path) { project in
                        ProjectBadge(logos: model.logos, projectPath: project.path, name: project.name, size: 40)
                    }
                    ProjectBadge(logos: model.logos, projectPath: "", name: "unknown", size: 40)
                }
                ForEach(rows) { row in
                    SessionRow(model: model, row: row, isSelected: false)
                }
                HStack(spacing: 12) {
                    ForEach(rows) { row in
                        SessionTile(model: model, row: row)
                    }
                }
                DecisionCard(model: model, card: card, isSelected: false, isReplying: false, canDecide: true)
                AttentionCard(model: model, item: item)
                SupervisorContextChip(model: model, panel: model.supervisorPanel)
            }
            .frame(width: 760)
        }
        assertAppearances(of: view, size: CGSize(width: 820, height: 900), named: "badges-everywhere")
    }
}
