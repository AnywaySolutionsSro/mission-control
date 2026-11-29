import AppKit
import Foundation
import MCProtocol
import SwiftUI
import Testing
import WebKit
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

    static func key(
        _ characters: String, _ flags: NSEvent.ModifierFlags = .command, keyCode: UInt16 = UndoKeyMonitor.zKeyCode
    ) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode))
    }

    @Test func commandZUndoesWhileAnUndoToastShows() throws {
        let model = makeModel()
        let undo = try Self.key("z")
        #expect(UndoKeyMonitor.handle(undo, model: model) === undo) // no Undo toast: passed on
        var undone = false
        model.showUndoToast("held", commit: {}, undo: { undone = true })
        // Shift-⌘Z, a plain z, a key without characters, or no model: passed on.
        let redo = try Self.key("z", [.command, .shift])
        #expect(UndoKeyMonitor.handle(redo, model: model) === redo)
        let plain = try Self.key("z", [])
        #expect(UndoKeyMonitor.handle(plain, model: model) === plain)
        let empty = try Self.key("")
        #expect(UndoKeyMonitor.handle(empty, model: model) === empty)
        #expect(UndoKeyMonitor.handle(undo, model: nil) === undo)
        #expect(!undone)
        #expect(UndoKeyMonitor.handle(undo, model: model) == nil)
        #expect(undone)
        #expect(model.toast == nil)
    }

    @Test func theShellInstallsTheMonitorOnceAndRemovesItOnQuit() throws {
        let rig = try ShellRig()
        var environment = rig.environment()
        var installs = 0
        var handler: ((NSEvent) -> NSEvent?)?
        var removed: [String] = []
        environment.installUndoKey = { model in
            installs += 1
            return UndoKeyMonitor.install(for: model) { mask, installed in
                #expect(mask == .keyDown)
                handler = installed
                return "token"
            }
        }
        environment.removeUndoKey = { removed.append($0 as? String ?? "?") }
        let shell = AppShell(environment: environment)
        #expect(installs == 1)
        #expect(shell.undoKeyMonitor as? String == "token")
        // The installed handler drives the shell's model.
        var undone = false
        shell.model.showUndoToast("held", commit: {}, undo: { undone = true })
        #expect(try handler?(Self.key("z")) == nil)
        #expect(undone)
        shell.prepareForTermination()
        #expect(removed == ["token"])
        #expect(shell.undoKeyMonitor == nil)
        shell.prepareForTermination() // removed once only
        #expect(removed == ["token"])
        // The test environment installs nothing by default.
        #expect(rig.environment().installUndoKey(shell.model) == nil)
        rig.environment().removeUndoKey("unused")
    }

    /// The live environment installs a real local key monitor, and removes it again.
    @Test func theLiveEnvironmentInstallsARealMonitorAndRemovesIt() throws {
        let live = AppEnvironment.live(notifications: { FakeNotificationCenter() }, makeRuntime: HostRuntime.fakeForShell)
        let token = try #require(live.installUndoKey(makeModel()))
        live.removeUndoKey(token)
    }

    @Test func theZKeyPositionCountsOnAnyLayout() throws {
        let model = makeModel()
        model.showUndoToast("held", commit: {}, undo: {})
        // A Cyrillic layout (or Caps Lock) types something else on the Z key.
        let cyrillic = try Self.key("я")
        #expect(UndoKeyMonitor.input(of: cyrillic) == KeyInput(key: "z", modifiers: .command))
        // Dvorak: the key typing "z" counts; the Z position, typing ";", does not.
        let dvorak = try Self.key("z", keyCode: 44)
        #expect(UndoKeyMonitor.input(of: dvorak) == KeyInput(key: "z", modifiers: .command))
        let semicolon = try Self.key(";")
        #expect(UndoKeyMonitor.input(of: semicolon) == KeyInput(key: ";", modifiers: .command))
        // Caps Lock types "Z": still ⌘Z.
        let capital = try Self.key("Z")
        #expect(UndoKeyMonitor.input(of: capital) == KeyInput(key: "z", modifiers: .command))
        // Another Latin letter on the Z position (QWERTZ's "y") is that letter.
        let qwertz = try Self.key("y")
        #expect(UndoKeyMonitor.input(of: qwertz) == KeyInput(key: "y", modifiers: .command))
        // A non-ASCII key elsewhere is read as typed.
        let elsewhere = try Self.key("ф", keyCode: 0)
        #expect(UndoKeyMonitor.input(of: elsewhere) == KeyInput(key: "ф", modifiers: .command))
        #expect(UndoKeyMonitor.handle(semicolon, model: model) === semicolon)
        #expect(UndoKeyMonitor.handle(cyrillic, model: model) == nil)
        #expect(model.toast == nil)
    }

    @Test func commandZStaysWithTextFieldsAndTheNewSessionPanel() {
        let model = makeModel()
        let undo = KeyInput(key: "z", modifiers: .command)
        model.showUndoToast("held", commit: {}, undo: {})
        #expect(model.shouldHandleUndoKey(undo))
        model.setEditing(.search, true)
        #expect(!model.shouldHandleUndoKey(undo))
        #expect(model.toast?.canUndo == true)
        model.setEditing(.search, false)
        model.beginNewSession()
        #expect(!model.shouldHandleUndoKey(undo))
        model.cancelNewSession()
        // The button still works by click.
        model.undoToast()
        #expect(model.toast == nil)
    }

    /// What has the keyboard is read when ⌘Z is pressed, not when the toast appeared.
    @Test func focusMovingAfterTheToastShowsDecidesTheKey() throws {
        let model = makeModel()
        var fieldFocused = false
        model.textFieldHasKeyboard = { fieldFocused }
        var undone = 0
        model.showUndoToast("held", commit: {}, undo: { undone += 1 })
        // Into a field (Settings › Supervisor, Review, Artifacts) after the toast showed.
        fieldFocused = true
        let undo = try Self.key("z")
        #expect(UndoKeyMonitor.handle(undo, model: model) === undo)
        #expect(model.toast?.canUndo == true)
        // Out of it again.
        fieldFocused = false
        #expect(UndoKeyMonitor.handle(undo, model: model) == nil)
        #expect(undone == 1)
        // The other way: the toast shows while a field has the keyboard, which then leaves.
        fieldFocused = true
        model.showUndoToast("held", commit: {}, undo: { undone += 1 })
        #expect(UndoKeyMonitor.handle(undo, model: model) === undo)
        fieldFocused = false
        #expect(UndoKeyMonitor.handle(undo, model: model) == nil)
        #expect(undone == 2)
    }

    @Test func textAndWebViewsKeepTheirOwnUndo() {
        #expect(!AppModel.keyWindowEditsText()) // no key window in tests
        #expect(!AppModel.responderTakesText(nil))
        #expect(!AppModel.responderTakesText(NSView()))
        #expect(AppModel.responderTakesText(NSTextView()))
        // An input method composing in a view that is not text (the live terminal).
        #expect(AppModel.responderTakesText(ComposingView(marked: true)))
        #expect(!AppModel.responderTakesText(ComposingView(marked: false)))
        let web = WKWebView()
        let inside = NSView()
        web.addSubview(inside)
        #expect(AppModel.responderTakesText(web))
        #expect(AppModel.responderTakesText(inside))
    }

    @Test func quittingWaitsForTheHostsAnswer() async throws {
        let rig = try ShellRig()
        let shell = try SettingsViewTests().shell(rig, role: .both)
        await SettingsViewTests().settle(shell)
        let model = shell.model
        // The sources list each connection asks for has come, so the next answer is the removal's.
        #expect(await eventually { model.projectSources.statuses != nil })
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
        #expect(model.projectSources.shownFolderSources.count == 2)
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
        #expect(model.projectSources.shownFolderSources.count == 2)
        #expect(model.projectSources.submitError == AppModel.sourcesOfflineMessage)
        #expect(model.toast?.canUndo != true)
    }

    @Test func aRemovalThatCannotBeSentComesBack() {
        let model = makeModel()
        model.apply(.projectSources(Self.listed))
        model.removeProjectSource("~/old")
        #expect(model.projectSources.shownFolderSources.count == 1)
        model.apply(.reconnecting(attempt: 1))
        model.flushHeldAction()
        #expect(removals == 0)
        #expect(model.projectSources.shownFolderSources.count == 2)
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
        // A list that still has it (asked for by something else) is not the answer.
        model.apply(.projectSources(Self.listed))
        #expect(sources.removalsInFlight == ["~/old"])
        model.apply(.error("not a project source"))
        #expect(sources.shownFolderSources.count == 2)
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

/// A text input client that is not an `NSText`, like the live terminal.
final class ComposingView: NSView, @MainActor NSTextInputClient {
    let marked: Bool

    init(marked: Bool) {
        self.marked = marked
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { nil }

    func hasMarkedText() -> Bool { marked }
    func insertText(_ string: Any, replacementRange: NSRange) {}
    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {}
    func unmarkText() {}
    func selectedRange() -> NSRange { NSRange(location: 0, length: 0) }
    func markedRange() -> NSRange { NSRange(location: NSNotFound, length: 0) }
    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? { nil }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect { .zero }
    func characterIndex(for point: NSPoint) -> Int { 0 }
}
