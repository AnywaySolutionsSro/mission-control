import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// Undo toasts: the model owns their deadline, ⌘Z undoes, quitting or closing sends, and a
/// held removal never comes back by itself nor stays hidden after it failed.
@MainActor
struct UndoToastTests {
    typealias F = ProjectFixtures
    let sent = SentMessages()

    func makeModel(connected: Bool = true) -> AppModel {
        let sent = sent
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.onSend = { sent.record($0) }
        model.projectSources.settle = nil
        if connected { model.apply(.connected) }
        return model
    }

    func openedProject() -> AppModel {
        let model = makeModel()
        model.apply(.supervisorBudget(F.budget(.active)))
        model.openProject(F.path)
        model.apply(.projectState(F.state()))
        return model
    }

    static let listed = [
        ProjectSourceStatus(source: ProjectSource(path: "~/code"), projectCount: 3),
        ProjectSourceStatus(source: ProjectSource(path: "~/old"), projectCount: 1),
    ]

    private var removals: Int {
        sent.all.filter { if case .removeProjectSource = $0 { true } else { false } }.count
    }

    // MARK: The deadline

    @Test func theDeadlineSendsWithNoViewPresent() async {
        let model = makeModel()
        model.undoLifetime = .milliseconds(20)
        var committed = false
        model.showUndoToast("held", commit: { committed = true }, undo: {})
        #expect(await eventually { committed })
        #expect(model.toast == nil)
    }

    @Test func hoveringPausesTheDeadline() async throws {
        let model = makeModel()
        model.undoLifetime = .milliseconds(30)
        var committed = false
        model.showUndoToast("held", commit: { committed = true }, undo: {})
        model.undoToastHovered(true)
        try await Task.sleep(for: .milliseconds(120))
        #expect(!committed)
        model.undoToastHovered(false)
        #expect(await eventually { committed })
        model.undoToastHovered(true) // nothing held: nothing happens
    }

    @Test func hoveringNeverKeepsItPastItsLongestLife() async {
        let model = makeModel()
        model.undoLifetime = .seconds(60)
        model.undoMaxLife = .milliseconds(60)
        var committed = false
        model.showUndoToast("held", commit: { committed = true }, undo: {})
        model.undoToastHovered(true)
        #expect(await eventually { committed })
    }

    @Test func aReplacingUndoToastHasItsOwnDeadline() async {
        let model = makeModel()
        model.undoLifetime = .milliseconds(40)
        var first = false, second = false
        model.showUndoToast("first", commit: { first = true }, undo: {})
        model.showUndoToast("second", commit: { second = true }, undo: {})
        #expect(first)
        #expect(await eventually { second })
    }

    @Test func aStaleDeadlineLeavesANewerToast() {
        let model = makeModel()
        model.showUndoToast("held", commit: {}, undo: {})
        model.expireUndoToast(UUID())
        #expect(model.toast?.message == "held")
    }

    @Test func quittingOrClosingTheWindowSendsAtOnce() {
        let model = makeModel()
        var committed = 0
        model.flushHeldAction() // nothing held
        model.showUndoToast("held", commit: { committed += 1 }, undo: {})
        // A window closing with another toast sends nothing; with this one, it does.
        model.flushHeldAction(toastId: UUID())
        #expect(committed == 0)
        model.flushHeldAction(toastId: model.toast?.id)
        #expect(committed == 1)
        model.showUndoToast("held", commit: { committed += 1 }, undo: {})
        model.flushHeldAction()
        #expect(committed == 2)
        #expect(model.toast == nil)
    }

    // MARK: ⌘Z

    @Test func commandZUndoesWhileAnUndoToastShows() {
        let model = makeModel()
        let undo = KeyInput(key: "z", modifiers: .command)
        #expect(!model.handle(undo)) // no Undo toast: not ours
        var undone = false
        model.showUndoToast("held", commit: {}, undo: { undone = true })
        #expect(model.handle(undo))
        #expect(undone)
        #expect(model.toast == nil)
        #expect(!AppModel.isUndo(KeyInput(key: "z", modifiers: [])))
    }

    @Test func commandZStaysWithTextFieldsAndTheNewSessionPanel() {
        let model = makeModel()
        let undo = KeyInput(key: "z", modifiers: .command)
        model.showUndoToast("held", commit: {}, undo: {})
        #expect(model.undoKeyIsActive)
        model.setEditing(.search, true)
        #expect(!model.undoKeyIsActive)
        #expect(!model.handle(undo))
        #expect(model.toast?.canUndo == true)
        model.setEditing(.search, false)
        model.beginNewSession()
        #expect(!model.undoKeyIsActive)
        #expect(!model.handle(undo))
        model.cancelNewSession()
        // The button still works by click.
        model.undoToast()
        #expect(model.toast == nil)
    }

    @Test func commandZStaysWithAnyFieldThatHasTheKeyboard() {
        let model = makeModel()
        model.showUndoToast("held", commit: {}, undo: {})
        #expect(!AppModel.keyWindowEditsText()) // no key window in tests
        // A field the model does not track (Settings › Supervisor, Review, Artifacts).
        model.textFieldHasKeyboard = { true }
        #expect(!model.undoKeyIsActive)
        #expect(!model.handle(KeyInput(key: "z", modifiers: .command)))
        #expect(model.toast?.canUndo == true)
    }

    @Test func quittingWaitsForTheHostsAnswer() async throws {
        let rig = try ShellRig()
        let shell = try SettingsViewTests().shell(rig, role: .both)
        await SettingsViewTests().settle(shell)
        let model = shell.model
        model.removeProjectSource("~/not-a-source")
        #expect(model.toast?.canUndo == true)
        // A generous limit: the real host answers in milliseconds, but a loaded machine is slow.
        await shell.prepareToQuit(within: .seconds(20))
        // Sent, and answered by the real host before quitting goes on.
        #expect(!model.awaitsHostAnswer)
        #expect(model.projectSources.submitError == "That folder isn’t a project source.")
        shell.prepareForTermination()
        await shell.shutdown()
    }

    @Test func anIdeaDismissalWaitsForTheHostToo() throws {
        let model = openedProject()
        #expect(!model.awaitsHostAnswer)
        model.dismissIdea(Fixtures.id(102))
        model.flushHeldAction()
        #expect(model.awaitsHostAnswer)
        model.apply(.ideaUpdated(F.idea(2, title: "x", status: .dismissed)))
        #expect(!model.awaitsHostAnswer)
    }

    // MARK: Ideas

    @Test func aStatePushDuringUndoDoesNotBringTheIdeaBack() {
        let model = openedProject()
        model.dismissIdea(Fixtures.id(102))
        model.apply(.projectState(F.state()))
        model.apply(.ideaUpdated(F.ideas[1]))
        #expect(model.projectPage?.ideas.map(\.id) == [Fixtures.id(101), Fixtures.id(103)])
        model.undoToast()
        #expect(model.projectPage?.ideas.count == 3)
    }

    @Test func undoRestoresTheIdeasDiscussion() throws {
        let model = openedProject()
        let page = try #require(model.projectPage)
        model.discussIdea(Fixtures.id(102))
        model.dismissIdea(Fixtures.id(102))
        #expect(page.discussingIdeaId == nil)
        model.undoToast()
        #expect(page.discussingIdeaId == Fixtures.id(102))
        model.dismissIdea(Fixtures.id(101)) // not under discussion: stays as it was
        model.undoToast()
        #expect(page.discussingIdeaId == Fixtures.id(102))
    }

    @Test func aDismissalThatCannotBeSentBringsTheIdeaBack() throws {
        let model = openedProject()
        let page = try #require(model.projectPage)
        model.dismissIdea(Fixtures.id(102))
        model.apply(.reconnecting(attempt: 1))
        model.flushHeldAction()
        #expect(page.ideas.count == 3)
        #expect(page.dismissing.isEmpty)
        #expect(model.toast?.message == AppModel.ideaNotDismissedMessage)
        #expect(!sent.all.contains(.dismissIdea(id: Fixtures.id(102), reason: nil)))
    }

    @Test func theHostsDismissalEndsTheHold() throws {
        let model = openedProject()
        let page = try #require(model.projectPage)
        model.dismissIdea(Fixtures.id(102))
        model.flushHeldAction()
        #expect(sent.all.last == .dismissIdea(id: Fixtures.id(102), reason: nil))
        #expect(page.dismissing.keys.contains(Fixtures.id(102)))
        model.apply(.ideaUpdated(F.idea(2, title: "x", status: .dismissed)))
        #expect(page.dismissing.isEmpty)
        model.dismissIdea(Fixtures.id(101))
        model.flushHeldAction()
        model.apply(.projectState(F.state(ideas: [F.idea(1, title: "y", status: .dismissed)])))
        #expect(page.dismissing.isEmpty)
        page.restoreIdea(Fixtures.id(101)) // no longer held: nothing comes back
        #expect(page.ideas.isEmpty)
        page.removeIdea(Fixtures.id(999)) // not on the page: nothing held
        #expect(page.dismissing.isEmpty)
    }

    @Test func aFailedWriteBringsARemovalBack() {
        let model = openedProject()
        model.apply(.projectSources(Self.listed))
        model.removeProjectSource("~/old")
        model.flushHeldAction()
        model.sendFailed(.removeProjectSource(path: "~/old", proof: nil))
        #expect(model.projectSources.shownStatuses?.count == 2)
        #expect(model.projectSources.removalsInFlight.isEmpty)
        model.dismissIdea(Fixtures.id(102))
        model.flushHeldAction()
        model.sendFailed(.dismissIdea(id: Fixtures.id(102), reason: nil))
        #expect(model.projectPage?.ideas.count == 3)
        model.sendFailed(.listAgents) // carries nothing to bring back
    }

    // MARK: Sources

    @Test func aRemovalWhoseConnectionWentDuringTouchIDIsNotHeld() {
        let model = makeModel()
        model.apply(.projectSources(Self.listed))
        model.apply(.reconnecting(attempt: 1))
        model.holdSourceRemoval("~/old", proof: nil)
        #expect(model.projectSources.shownStatuses?.count == 2)
        #expect(model.projectSources.submitError == AppModel.sourcesOfflineMessage)
        #expect(model.toast?.canUndo != true)
    }

    @Test func aRemovalThatCannotBeSentComesBack() {
        let model = makeModel()
        model.apply(.projectSources(Self.listed))
        model.removeProjectSource("~/old")
        #expect(model.projectSources.shownStatuses?.count == 1)
        model.apply(.reconnecting(attempt: 1))
        model.flushHeldAction()
        #expect(removals == 0)
        #expect(model.projectSources.shownStatuses?.count == 2)
        #expect(model.projectSources.submitError == AppModel.sourcesOfflineMessage)
    }

    @Test func aRefusedRemovalComesBackWithTheReason() {
        let model = makeModel()
        let sources = model.projectSources
        model.apply(.projectSources(Self.listed))
        #expect(!sources.noteError("unrelated")) // nothing in flight
        model.removeProjectSource("~/old")
        model.flushHeldAction()
        #expect(removals == 1)
        #expect(sources.removalsInFlight == ["~/old"])
        model.apply(.error("not a project source"))
        #expect(sources.shownStatuses?.count == 2)
        #expect(sources.removalsInFlight.isEmpty)
        #expect(sources.submitError == "not a project source")
        // The error is not swallowed: it may be about something else.
        #expect(model.toast?.message == "not a project source")
    }

    // MARK: Decided for you

    @Test func theFeedIsCappedApartFromTheUsersDecisions() {
        let automatic = (0..<(AppModel.decidedLimit + 2)).map {
            Fixtures.resolved(Fixtures.decision(1000 + $0, session: "s-7f3a", headline: "r", detail: "d", age: 1), .allowed, by: .rule("r"))
        }
        let mine = (0..<(AppModel.decidedLimit + 2)).map {
            Fixtures.resolved(Fixtures.decision(5000 + $0, session: "s-7f3a", headline: "u", detail: "d", age: 1), .allowed)
        }
        let capped = AppModel.capped(mine + automatic)
        #expect(capped.count == 2 * AppModel.decidedLimit)
        #expect(capped.filter { $0.decidedBy == .user }.count == AppModel.decidedLimit)
    }
}
