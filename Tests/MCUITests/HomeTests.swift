import AppKit
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

@MainActor
extension Models {
    /// The typical window on Home, every source reporting (`DashboardFixtures` at `level`).
    static func home(_ level: DashboardFixtures.Level = .normal, sent: SentMessages? = nil) -> AppModel {
        let model = DashboardFixtures.model(level, sent: sent)
        model.show(.home)
        return model
    }
}

/// Home's numbers, sessions and projects, derived from the model.
@MainActor
struct HomeModelTests {
    @Test func statsCountApprovalsQuestionsSessionsAndProjects() {
        let model = Models.typical()
        let home = model.home
        #expect(home.stats.map(\.id) == ["approvals", "questions", "sessions", "working", "projects"])
        #expect(home.stats.map(\.value) == ["3", "0", "5", "1", "\(model.sidebarProjects.count)"])
        #expect(home.stats.map(\.tone) == [.signal, .calm, .calm, .accent, .calm])
        #expect(home.approvalCount == 3 && home.questionCount == 0 && !home.isQuiet)
        #expect(home.usage == model.dashboard.usage)

        let empty = Models.empty().home
        #expect(empty.isQuiet && empty.groups.isEmpty)
        #expect(empty.stats.map(\.tone) == [.calm, .calm, .calm, .calm, .calm])
    }

    @Test func aQuestionCountsAsAQuestion() {
        let model = Models.typical()
        model.apply(.event(seq: 30, .decisionCreated(QuestionUIFixtures.record(90, QuestionUIFixtures.restore, session: "s-9b10"))))
        let home = model.home
        #expect(home.questionCount == 1 && home.approvalCount == 3)
        #expect(home.stats[1].tone == .signal)
    }

    @Test func sessionsAreGroupedByProjectWithTheirLatestLine() throws {
        let model = Models.typical()
        model.openLiveView(sessionId: "s-9b10")
        model.apply(.timeline(sessionId: "s-9b10", items: TimelineFixtures.withPlan, reset: true))
        model.show(.home)
        let home = model.home
        #expect(home.groups.map(\.name) == model.sessionGroups.map(\.name))
        let docs = try #require(home.groups.first { $0.name == "docs-site" }?.sessions.first)
        #expect(docs.id == "s-9b10")
        #expect(docs.activity != "Rewrite the pairing guide")
        let atelier = try #require(home.groups.first { $0.name == "atelier" }?.sessions.first)
        #expect(atelier.activity == "Ship the gallery grid")
    }

    @Test func theLatestLineFallsBackToTheTaskThenADefault() {
        let taskless = SessionRowModel(Fixtures.session("s-1", project: "p", status: .idle, age: 0, task: nil))
        #expect(HomeModel.line(taskless, activity: nil).activity == HomeModel.idleActivity)
        #expect(HomeModel.line(taskless, activity: "\u{200B}").activity == HomeModel.idleActivity)
        #expect(HomeModel.line(taskless, activity: "Ran the tests").activity == "Ran the tests")
        let long = String(repeating: "x", count: 400)
        #expect(HomeModel.line(taskless, activity: long).activity.count <= HomeModel.Limits.activity)
    }

    @Test func latestActivityReadsTheConversationBackwards() {
        let at = Fixtures.now
        let call = ToolCallRow(ToolCall(toolUseId: "t1", name: "Bash", summary: "swift test", status: .succeeded))
        let bare = ToolCallRow(ToolCall(toolUseId: "t2", name: "Read", summary: "", status: .succeeded))
        #expect(HomeModel.latestActivity([]) == nil)
        #expect(HomeModel.latestActivity([.user(id: "u", at: at, text: "hi")]) == nil)
        #expect(HomeModel.latestActivity([.assistant(id: "a", at: at, text: "Done."), .user(id: "u", at: at, text: "hi")]) == "Done.")
        #expect(HomeModel.latestActivity([.assistant(id: "a", at: at, text: "x"), .tools(id: "t", calls: [call])]) == "Bash swift test")
        #expect(HomeModel.latestActivity([.tools(id: "t", calls: [bare])]) == "Read")
        #expect(HomeModel.latestActivity([.assistant(id: "a", at: at, text: "Earlier"), .tools(id: "t", calls: [])]) == "Earlier")
    }

    @Test func projectsPutWaitingThenBusyFirstAndAreCapped() {
        func project(_ name: String, waiting: Bool = false, sessions: Int = 0) -> SidebarProject {
            let rows = (0..<sessions).map { SessionRowModel(Fixtures.session("\(name)-\($0)", project: name, status: .idle, age: 0, task: nil)) }
            return SidebarProject(id: "/p/" + name, name: name, isWaiting: waiting, sessions: rows)
        }
        let rows = HomeModel.projectRows([
            project("a"), project("b", sessions: 2), project("c", waiting: true, sessions: 1), project("d", sessions: 1),
        ])
        #expect(rows.map(\.name) == ["c", "b", "d", "a"])
        #expect(rows.map(\.sessionsLabel) == ["1 session", "2 sessions", "1 session", "no sessions"])
        let many = HomeModel.projectRows((0..<20).map { project("p\($0)") })
        #expect(many.count == HomeModel.Limits.projects)
    }

    @Test func theDockFitsFromElevenHundredPoints() {
        let rail = Metrics.sidebarRailWidth + 2 * Metrics.windowInset
        #expect(HomeLayout.docks(width: 1_100 - rail))
        #expect(!HomeLayout.docks(width: 1_099 - rail))
        #expect(HomeLayout.dockWidth >= 340)
    }

    @Test func monogramsAndLabels() {
        #expect(HomeProjectLogo.monogram("atelier") == "A")
        #expect(HomeProjectLogo.monogram("-9lives") == "9")
        #expect(HomeProjectLogo.monogram("---") == "•")
        #expect(HomeNeedsYou.othersTitle(2) == "2 more in the Inbox")
        #expect(HomeStatTile.color(.calm) == Palette.textPrimary)
        #expect(HomeStatTile.color(.signal) == Palette.warning)
        #expect(HomeStatTile.color(.accent) == Palette.accent)
    }
}

/// Home as an area: ⌘0, the landing area, health, keys and the docked supervisor.
@MainActor
struct HomeAreaTests {
    let sent = SentMessages()

    func model() -> AppModel {
        let model = Models.typical()
        let sent = sent
        model.onSend = { sent.record($0) }
        return model
    }

    @Test func commandZeroShowsHomeAndHomeWatchesHealth() {
        let model = model()
        #expect(model.handle(KeyInput(key: "0", modifiers: .command)))
        #expect(model.selection.area == .home && model.isShowingHome)
        #expect(sent.all.contains(.watchHealth))
        model.show(.dashboard)
        #expect(!sent.all.contains(.unwatchHealth))
        model.show(.inbox)
        #expect(sent.all.filter { $0 == .unwatchHealth }.count == 1)
        model.show(.home)
        model.openProject("/Users/me/code/atelier")
        #expect(!model.isShowingHome && !model.isSupervisorDocked)
    }

    @Test func decisionKeysWorkOnHome() {
        let model = model()
        model.show(.home)
        let first = model.cards[0].id
        #expect(model.decidableCard?.id == first)
        #expect(model.handle(KeyInput(key: "j", modifiers: [])))
        #expect(model.selectedCard?.id == model.cards[1].id)
        #expect(model.handle(KeyInput(key: "a", modifiers: [])))
        #expect(sent.all.contains { if case .decide = $0 { true } else { false } })
        #expect(model.handle(KeyInput(key: "p", modifiers: [])))
        #expect(model.isShowingProject)
        model.show(.home)
        #expect(model.handle(KeyInput(key: "o", modifiers: [])))
        #expect(model.selection.area == .sessions)
    }

    @Test func homeDocksTheSupervisorAndSubscribesOnce() {
        let model = model()
        model.show(.home)
        #expect(model.isSupervisorDocked && sent.all.filter { $0 == .openSupervisor }.count == 1)
        // The ⌘J panel opened and closed while docked sends nothing more.
        model.openSupervisorPanel()
        model.closeSupervisorPanel()
        #expect(!sent.all.contains(.closeSupervisor))
        // A narrow window undocks: nothing to show, so the thread is closed.
        model.setHomeDockFits(false)
        model.setHomeDockFits(false)
        #expect(!model.isSupervisorDocked && sent.all.filter { $0 == .closeSupervisor }.count == 1)
        model.setHomeDockFits(true)
        #expect(sent.all.filter { $0 == .openSupervisor }.count == 2)
        model.show(.inbox)
        #expect(sent.all.filter { $0 == .closeSupervisor }.count == 2)
    }

    @Test func leavingHomeDropsTheDockedKeyboardUnlessThePanelIsOpen() {
        let model = model()
        model.show(.home)
        #expect(model.perform(.toggleSupervisor))
        #expect(model.supervisorPanel.isFocused && !model.supervisorPanel.isOpen && !model.rootTakesKeyboard)
        let blur = model.blurToken
        model.show(.decided)
        #expect(!model.supervisorPanel.isFocused && model.blurToken == blur + 1)

        model.show(.home)
        model.openSupervisorPanel()
        model.toggleSupervisorPanel()
        model.show(.inbox)
        #expect(model.supervisorPanel.isFocused && model.supervisorPanel.isOpen)
    }

    @Test func commandJOnHomeFocusesTheDockInsteadOfASecondPanel() {
        let model = model()
        model.show(.home)
        model.toggleSupervisorPanel()
        #expect(model.supervisorPanel.isFocused && !model.supervisorPanel.isOpen)
        let blur = model.blurToken
        model.toggleSupervisorPanel()
        #expect(!model.supervisorPanel.isFocused && model.blurToken == blur + 1)
        model.leaveDockedSupervisor()
        #expect(model.blurToken == blur + 1)
        model.toggleSupervisorPanel()
        SupervisorPanelComposer(model: model, panel: model.supervisorPanel, isDocked: true).command(.cancel).ignore()
        #expect(!model.supervisorPanel.isFocused && !model.supervisorPanel.isOpen)
    }

    @Test func theDockResubscribesAfterAReconnect() {
        let model = model()
        model.apply(.reconnecting(attempt: 1))
        model.show(.home)
        #expect(!sent.all.contains(.openSupervisor))
        model.apply(.connected)
        #expect(sent.all.filter { $0 == .openSupervisor }.count == 1)
    }

    @Test func theContextIsHome() {
        let model = model()
        model.show(.home)
        #expect(model.supervisorTarget == .home && model.panelTarget == .home)
        #expect(model.panelContextLabel == "Home · 3 waiting")
        #expect(model.supervisorQuickActions == [.homeFirst, .dashboardWorry])
        let context = model.supervisorContext(for: .home)
        #expect(context.area == .dashboard && context.item == "home")
        #expect(context.excerpt.hasPrefix("The user is on Home"))
        #expect(context.excerpt.contains("Claude 7-day limit used:"))
        #expect(context.excerpt.contains("3 approval request(s) waiting.\n- Push to main"))
        #expect(context.excerpt.contains("5 session(s):"))
        #expect(context.excerpt.contains("Projects: \(model.sidebarProjects.count)"))
        #expect(context.byteCount <= SupervisorContext.maxBytes)
        model.supervisorPanel.draft = "What first?"
        model.sendSupervisorMessage()
        #expect(sent.all.last == .sendSupervisorMessage(text: "What first?", context: context))
    }

    @Test func viewButtonsOpenWhatTheyShow() throws {
        let model = model()
        model.show(.home)
        HomeNeedsYou(model: model).openInbox()
        #expect(model.selection.area == .inbox)
        let line = try #require(model.home.groups.first?.sessions.first)
        HomeSessionLineView(model: model, line: line).open()
        #expect(model.selection.area == .sessions && model.selection.sessionId == line.id)
        let row = try #require(model.home.projects.first)
        HomeProjectRowView(model: model, row: row, logo: nil).open()
        #expect(model.selection.projectPath == row.id)
    }
}

extension Bool {
    /// Discards a result a test does not check.
    func ignore() {}
}
