import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// Sessions to switch between: three in atelier (one waiting on you, one idle with work in
/// the background), one waiting in billing-api, one working in docs-site.
enum SwitchFixtures {
    typealias F = Fixtures

    static let sessions: [SessionInfo] = [
        F.session("s-7f3a", project: "atelier", status: .waitingOnMe, age: 720, task: "Ship the gallery grid"),
        F.session("s-a111", project: "atelier", status: .working, age: 30, task: "Tidy the header"),
        F.session("s-b222", project: "atelier", status: .idle, age: 90, task: "Watch CI")
            .with(backgroundTasks: [BackgroundFixtures.watch]),
        F.session("s-21c9", project: "billing-api", status: .waitingOnMe, age: 360, task: "Upgrade", agent: .codex),
        F.session("s-9b10", project: "docs-site", status: .working, age: 2, task: "Rewrite the guide", agent: .codex),
        F.session("s-e5d2", project: "search-svc", status: .idle, age: 180, task: "Fix flaky test")
            .with(trustPrompt: .folder),
    ]

    static let atelier = "/Users/me/code/atelier"

    @MainActor static func model() -> AppModel {
        let model = AppModel(now: F.now, clock: { F.now })
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: sessions, pending: [])))
        model.apply(.projects(F.projects))
        return model
    }
}

@MainActor
struct SessionSwitchTests {
    typealias S = SwitchFixtures

    // MARK: The current project

    @Test func nothingIsCurrentOnAnArea() {
        let model = S.model()
        model.show(.inbox)
        #expect(model.currentProjectPath == nil)
        #expect(model.currentProjectSessions.isEmpty)
    }

    @Test func theProjectPageIsCurrent() {
        let model = S.model()
        model.openProject(S.atelier)
        #expect(model.currentProjectPath == S.atelier)
        #expect(Set(model.currentProjectSessions.map(\.id)) == ["s-7f3a", "s-a111", "s-b222"])
    }

    @Test func theShownSessionsProjectIsCurrent() {
        let model = S.model()
        model.openLiveView(sessionId: "s-a111")
        #expect(model.currentProjectPath == S.atelier)
        #expect(model.siblingSessions.map(\.id) == model.currentProjectSessions.map(\.id))
        model.show(.sessions)
        model.select(session: "s-21c9")
        #expect(model.currentProjectPath == "/Users/me/code/billing-api")
    }

    @Test func anUnknownProjectHasNoSessions() {
        let model = S.model()
        model.openProject("/Users/me/code/elsewhere")
        #expect(model.currentProjectPath == "/Users/me/code/elsewhere")
        #expect(model.currentProjectSessions.isEmpty)
        // With none of its own to step to, the sidebar's first opens.
        #expect(model.stepSession(by: 1))
        #expect(model.selection.sessionId == model.sidebarSessionIds.first)
    }

    @Test func noSessionShownMeansNoCurrentProject() {
        let model = S.model()
        model.show(.sessions)
        #expect(model.currentProjectPath == nil)
        #expect(model.siblingSessions.isEmpty)
    }

    // MARK: Switching

    @Test func switchingOpensTheSessionFromAnywhere() {
        let model = S.model()
        model.openProject(S.atelier)
        model.toggleSessionList()
        model.switchToSession("s-b222")
        #expect(model.isShowingSession)
        #expect(model.selection.sessionId == "s-b222")
        #expect(model.isSessionListShown)
        #expect(!model.isShowingProject)
    }

    // MARK: The sessions list beside the session

    @Test func theListIsShownByDefault() {
        let model = S.model()
        #expect(model.isSessionListShown)
        model.openLiveView(sessionId: "s-7f3a")
        #expect(model.isSessionListShown)
    }

    @Test func selectingOrSwitchingSessionsNeverHidesTheList() {
        let model = S.model()
        model.openLiveView(sessionId: "s-7f3a")
        model.select(session: "s-a111")
        #expect(model.isSessionListShown)
        model.switchToSession("s-21c9")
        #expect(model.stepSession(by: 1))
        #expect(model.isSessionListShown)
    }

    @Test func onlyItsButtonHidesItAndItStaysHiddenWhileSwitchingInTheArea() {
        let model = S.model()
        model.openLiveView(sessionId: "s-7f3a")
        model.toggleSessionList()
        #expect(!model.isSessionListShown)
        model.select(session: "s-a111")
        model.switchToSession("s-b222")
        #expect(model.stepSession(by: 1))
        #expect(!model.isSessionListShown)
    }

    @Test func leavingTheAreaResetsAHiddenList() {
        let model = S.model()
        model.openLiveView(sessionId: "s-7f3a")
        model.toggleSessionList()
        model.show(.inbox)
        #expect(model.isSessionListShown)
        model.show(.sessions)
        model.toggleSessionList()
        model.openProject(S.atelier)
        #expect(model.isSessionListShown)
        model.switchToSession("s-a111")
        model.toggleSessionList()
        model.closeProjectPage()
        #expect(!model.isSessionListShown)
    }

    @Test func nextAndPreviousFollowTheSidebarsOrderAndWrap() throws {
        let model = S.model()
        model.openLiveView(sessionId: "s-7f3a")
        let order = model.sidebarSessionIds
        let start = try #require(order.firstIndex(of: "s-7f3a"))
        #expect(order.count > model.currentProjectSessions.count)
        #expect(model.stepSession(by: 1))
        #expect(model.selection.sessionId == order[(start + 1) % order.count])
        for _ in 1..<order.count {
            #expect(model.stepSession(by: 1))
        }
        #expect(model.selection.sessionId == "s-7f3a")
        #expect(model.stepSession(by: -1))
        #expect(model.selection.sessionId == order[(start + order.count - 1) % order.count])
    }

    @Test func theNthSessionIsTheSidebarsNth() {
        let model = S.model()
        model.show(.home)
        let order = model.sidebarSessionIds
        #expect(model.openSession(at: 1))
        #expect(model.selection.sessionId == order[1])
        #expect(model.isShowingSession)
        #expect(model.perform(.session(0)))
        #expect(model.selection.sessionId == order[0])
        #expect(!model.openSession(at: order.count))
        #expect(!model.openSession(at: -1))
        #expect(!model.openSession(at: .max))
        #expect(model.selection.sessionId == order[0])
        #expect(model.handle(KeyInput(key: "2", modifiers: [.option, .command])))
        #expect(model.selection.sessionId == order[1])
    }

    @Test func fromTheProjectPageNextOpensItsFirstSessionAndPreviousItsLast() {
        let model = S.model()
        model.openProject(S.atelier)
        let order = model.currentProjectSessions.map(\.id)
        #expect(model.stepSession(by: 1))
        #expect(model.selection.sessionId == order.first)
        #expect(model.isShowingSession)
        model.openProject(S.atelier)
        #expect(model.stepSession(by: -1))
        #expect(model.selection.sessionId == order.last)
    }

    @Test func steppingFromAnotherAreaOpensTheSidebarsFirstOrLast() {
        let model = S.model()
        model.show(.home)
        #expect(model.stepSession(by: 1))
        #expect(model.selection.sessionId == model.sidebarSessionIds.first)
        model.show(.home)
        #expect(model.stepSession(by: -1))
        #expect(model.selection.sessionId == model.sidebarSessionIds.last)
        let empty = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        empty.show(.home)
        #expect(!empty.stepSession(by: 1))
        #expect(empty.selection.area == .home)
    }

    @Test func nextNeedingYouCyclesEveryProjectsWaitingSessions() {
        let model = S.model()
        model.show(.home)
        let waiting = model.sessionsNeedingYou.map(\.id)
        // Working and idle sessions never wait on you, nor does the trust question an older
        // host's terminal engine reported.
        #expect(Set(waiting) == ["s-7f3a", "s-21c9"])
        #expect(model.openNextNeedingYou())
        #expect(model.selection.sessionId == waiting[0])
        #expect(model.openNextNeedingYou())
        #expect(model.selection.sessionId == waiting[1])
        #expect(model.openNextNeedingYou())
        #expect(model.selection.sessionId == waiting[0])
    }

    @Test func nextNeedingYouWithNothingWaitingDoesNothing() {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: [S.sessions[1]], pending: [])))
        model.show(.inbox)
        #expect(!model.openNextNeedingYou())
        #expect(model.selection.area == .inbox)
    }

    // MARK: Keyboard

    @Test func theShortcutsMapToTheSwitchIntents() {
        #expect(KeyMap.intent(for: KeyInput(key: "]", modifiers: .command)) == .nextSession)
        #expect(KeyMap.intent(for: KeyInput(key: "[", modifiers: .command)) == .previousSession)
        #expect(KeyMap.intent(for: KeyInput(key: "\t", modifiers: .control)) == .nextSession)
        #expect(KeyMap.intent(for: KeyInput(key: "\t", modifiers: [.control, .shift])) == .previousSession)
        #expect(KeyMap.intent(for: KeyInput(key: "\r", modifiers: .command)) == .jumpToApproval)
        #expect(KeyMap.intent(for: KeyInput(key: "x", modifiers: .control)) == nil)
    }

    @Test func theShortcutsWorkWhileTheComposerHasTheKeyboard() {
        let model = S.model()
        model.openLiveView(sessionId: "s-7f3a")
        #expect(model.focusComposer())
        #expect(model.isTextInputFocused)
        #expect(model.handle(KeyInput(key: "]", modifiers: .command)))
        #expect(model.selection.sessionId != "s-7f3a")
        #expect(model.handle(KeyInput(key: "[", modifiers: .command)))
        #expect(model.selection.sessionId == "s-7f3a")
        #expect(model.handle(KeyInput(key: "\t", modifiers: .control)))
        #expect(model.selection.sessionId != "s-7f3a")
        #expect(model.handle(KeyInput(key: "\t", modifiers: [.control, .shift])))
        #expect(model.selection.sessionId == "s-7f3a")
        // A plain key still belongs to the composer.
        #expect(!model.handle(KeyInput(key: "]", modifiers: [])))
    }

    @Test func theIntentsReportWhetherAnythingOpened() {
        let model = S.model()
        model.show(.decided)
        #expect(model.perform(.jumpToApproval))
        #expect(model.isShowingSession)
        #expect(model.perform(.nextSession))
        #expect(model.perform(.previousSession))
        let empty = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        #expect(!empty.perform(.nextSession))
        #expect(!empty.perform(.previousSession))
        #expect(!empty.perform(.jumpToApproval))
        #expect(!empty.perform(.session(0)))
    }

    @Test func theNewSessionPanelKeepsTheSwitchKeys() {
        let model = S.model()
        model.openLiveView(sessionId: "s-7f3a")
        model.beginNewSession()
        #expect(!model.perform(.nextSession))
        #expect(model.selection.sessionId == "s-7f3a")
    }
}
