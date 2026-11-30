import AppKit
import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// A clock the test moves by hand (type-to-select forgets a name after a pause).
final class ManualClock: @unchecked Sendable {
    var now = Fixtures.now
}

/// The keyboard-first New session panel: project, then permissions, then the prompt.
@MainActor
@Suite(.testWindows)
struct NewSessionFlowTests {
    let sent = SentMessages()
    let clock = ManualClock()

    /// Projects sorted by name: atelier, billing-api, docs-site, ingest-worker,
    /// mission-control, search-svc.
    func makeModel(defaults: SessionDefaults? = nil, projects: [ProjectInfo] = Fixtures.projects) -> AppModel {
        let (sent, clock) = (sent, clock)
        let model = AppModel(now: Fixtures.now, clock: { clock.now })
        model.onSend = { sent.record($0) }
        if let defaults {
            model.useSessionDefaults(defaults)
        }
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        if !projects.isEmpty {
            model.apply(.projects(projects))
        }
        return model
    }

    @discardableResult
    func press(_ model: AppModel, _ key: Character, _ modifiers: EventModifiers = []) -> Bool {
        model.handle(KeyInput(key: key, modifiers: modifiers))
    }

    func path(_ name: String) -> String {
        "/Users/me/code/" + name
    }

    static let up = KeyEquivalent.upArrow.character
    static let down = KeyEquivalent.downArrow.character
    static let left = KeyEquivalent.leftArrow.character
    static let right = KeyEquivalent.rightArrow.character
    static let enter = KeyEquivalent.return.character
    static let tab = KeyEquivalent.tab.character
    static let escape = KeyEquivalent.escape.character

    // MARK: Steps

    @Test func itOpensOnTheProjectStepWithTheFirstProjectHighlighted() {
        let model = makeModel()
        model.beginNewSession()
        #expect(model.isComposingSession)
        #expect(model.newSessionStep == .project)
        #expect(model.newSessionProjectPath == path("atelier"))
        #expect(model.newSessionError == nil)
    }

    @Test func arrowsAndJKMoveTheHighlightAndWrap() {
        let model = makeModel()
        model.beginNewSession()
        #expect(press(model, Self.down))
        #expect(model.newSessionProjectPath == path("billing-api"))
        #expect(press(model, "j"))
        #expect(model.newSessionProjectPath == path("docs-site"))
        #expect(press(model, "k"))
        #expect(press(model, Self.up))
        #expect(model.newSessionProjectPath == path("atelier"))
        #expect(press(model, Self.up))
        #expect(model.newSessionProjectPath == path("search-svc"))
        #expect(model.newSessionStep == .project)
    }

    @Test func returnWalksProjectPermissionsNamePromptAndStarts() {
        let model = makeModel()
        model.beginNewSession()
        press(model, Self.down)
        #expect(press(model, Self.enter))
        #expect(model.newSessionStep == .permissions)
        #expect(press(model, Self.right))
        #expect(model.newSessionPermissionMode == .acceptEdits)
        #expect(press(model, Self.enter))
        #expect(model.newSessionStep == .name)
        // Return in the (empty) Name step moves on; it never starts the session.
        model.confirmNewSessionStep()
        #expect(model.newSessionStep == .prompt)
        model.newSessionPrompt = "Fix the flaky test"
        #expect(press(model, Self.enter))
        #expect(sent.all.last == .startSession(
            projectPath: path("billing-api"), prompt: "Fix the flaky test", permissionMode: .acceptEdits))
        #expect(!model.isComposingSession)
        #expect(model.newSessionStep == .project)
        #expect(model.newSessionPrompt.isEmpty)
    }

    @Test func typingLettersJumpsToAProjectByName() {
        let model = makeModel()
        model.beginNewSession()
        #expect(press(model, "d"))
        #expect(model.newSessionProjectPath == path("docs-site"))
        #expect(press(model, "o"))
        #expect(model.newSessionTypeahead == "do")
        #expect(model.newSessionProjectPath == path("docs-site"))
        // While a name is being typed, j and k are letters ("i" then "j" matches nothing,
        // and neither does a fresh "j", so the highlight stays).
        clock.now += 5
        press(model, "i")
        #expect(model.newSessionProjectPath == path("ingest-worker"))
        #expect(press(model, "j"))
        #expect(model.newSessionProjectPath == path("ingest-worker"))
        #expect(model.newSessionTypeahead == "j")
        // A letter that does not continue the name starts a new one.
        clock.now += 0.5
        press(model, "s")
        #expect(model.newSessionProjectPath == path("search-svc"))
        #expect(model.newSessionTypeahead == "s")
        // After a pause j moves again, and a capital letter matches too.
        clock.now += 5
        press(model, "j")
        #expect(model.newSessionProjectPath == path("atelier"))
        #expect(press(model, "B", .shift))
        #expect(model.newSessionProjectPath == path("billing-api"))
        #expect(!press(model, "/"))
        #expect(press(model, "J", .shift))
        #expect(model.newSessionProjectPath == path("billing-api"))
        #expect(!press(model, "x", .option))
    }

    @Test func arrowsStillMoveWhileANameIsTyped() {
        let model = makeModel()
        model.beginNewSession()
        press(model, "m")
        #expect(model.newSessionProjectPath == path("mission-control"))
        press(model, Self.down)
        #expect(model.newSessionProjectPath == path("search-svc"))
        #expect(model.newSessionTypeahead.isEmpty)
    }

    @Test func permissionKeysMoveWrapAndPick() {
        let model = makeModel()
        model.beginNewSession()
        model.goToNewSessionStep(.permissions)
        #expect(press(model, Self.left))
        #expect(model.newSessionPermissionMode == .bypass)
        #expect(press(model, Self.down))
        #expect(model.newSessionPermissionMode == .rules)
        #expect(press(model, Self.up))
        #expect(press(model, Self.right))
        #expect(model.newSessionPermissionMode == .rules)
        #expect(!press(model, "5"))
        #expect(!press(model, "x"))
        #expect(!press(model, "2", .shift))
        #expect(model.newSessionStep == .permissions)
        #expect(press(model, "2"))
        #expect(model.newSessionPermissionMode == .acceptEdits)
        #expect(model.newSessionStep == .name)
    }

    @Test(arguments: [(Character("1"), PermissionMode.rules), ("2", .acceptEdits), ("3", .plan), ("4", .bypass)])
    func digitsPickAMode(key: Character, mode: PermissionMode) {
        #expect(NewSessionKeyMap.key(for: KeyInput(key: key, modifiers: []), step: .permissions, isTyping: false)
            == .pickMode(mode))
    }

    @Test func tabAndShiftTabMoveBetweenStepsInOrder() {
        let model = makeModel()
        model.beginNewSession()
        #expect(press(model, Self.tab))
        #expect(model.newSessionStep == .permissions)
        #expect(press(model, Self.tab))
        #expect(model.newSessionStep == .name)
        #expect(press(model, Self.tab))
        #expect(model.newSessionStep == .prompt)
        #expect(press(model, Self.tab))
        #expect(model.newSessionStep == .project)
        #expect(press(model, Self.tab, .shift))
        #expect(model.newSessionStep == .prompt)
        #expect(press(model, NewSessionKeyMap.backtab, .shift))
        #expect(model.newSessionStep == .name)
        #expect(press(model, NewSessionKeyMap.backtab, .shift))
        #expect(model.newSessionStep == .permissions)
        // The prompt's own keys belong to its editor.
        model.goToNewSessionStep(.prompt)
        #expect(!press(model, "a"))
    }

    @Test func commandReturnStartsFromAnyStepAndAnEmptyPromptIsNoPrompt() {
        let model = makeModel()
        model.beginNewSession()
        #expect(!press(model, "x", .command))
        #expect(press(model, Self.enter, .command))
        #expect(sent.all.last == .startSession(projectPath: path("atelier"), prompt: nil, permissionMode: .rules))
        #expect(!model.isComposingSession)

        model.beginNewSession()
        model.goToNewSessionStep(.permissions)
        model.newSessionPrompt = "   "
        #expect(press(model, Self.enter, .command))
        #expect(sent.all.last == .startSession(projectPath: path("atelier"), prompt: nil, permissionMode: .rules))
    }

    @Test(arguments: [
        ("purge", "Write at least two words: Claude reads a single word as a command."),
        ("  update\n", "Write at least two words: Claude reads a single word as a command."),
        ("-p do it", "A prompt can’t start with “-”: Claude would read it as an option."),
    ])
    func aPromptTheHostWouldRefuseIsExplainedInline(prompt: String, message: String) {
        let model = makeModel()
        model.beginNewSession()
        let before = sent.all
        model.newSessionPrompt = prompt
        #expect(press(model, Self.enter, .command))
        #expect(sent.all == before)
        #expect(model.isComposingSession)
        #expect(model.newSessionStep == .prompt)
        #expect(model.newSessionError == message)
        // Editing the prompt clears the message.
        model.newSessionPrompt = prompt + " now"
        #expect(model.newSessionError == nil)
    }

    @Test func thePromptCheckMatchesTheHost() {
        #expect(NewSessionPrompt.problem("", agent: .claude) == nil)
        #expect(NewSessionPrompt.problem("Fix the build", agent: .claude) == nil)
        #expect(NewSessionPrompt.problem("fix\tit", agent: .claude) == nil)
        #expect(NewSessionPrompt.problem("—dash is fine", agent: .claude) == nil)
    }

    @Test func thePromptCheckNamesTheChosenAgent() {
        #expect(NewSessionPrompt.problem("purge", agent: .codex) == "Write at least two words: Codex reads a single word as a command.")
        #expect(NewSessionPrompt.problem("-p go", agent: .codex) == "A prompt can’t start with “-”: Codex would read it as an option.")
        #expect(NewSessionPrompt.problem("purge", agent: .unknown) == "Write at least two words: The agent reads a single word as a command.")
    }

    @Test func withoutProjectsTheStepWaitsAndTheFirstListedIsHighlighted() {
        let model = makeModel(projects: [])
        model.beginNewSession()
        #expect(sent.all == [.listProjects])
        #expect(model.newSessionProjectPath == nil)
        press(model, Self.enter)
        #expect(model.newSessionStep == .project)
        press(model, Self.down)
        #expect(model.newSessionProjectPath == nil)
        model.goToNewSessionStep(.prompt)
        model.submitNewSession()
        #expect(model.newSessionStep == .project)
        #expect(sent.all == [.listProjects])

        model.apply(.projects(Fixtures.projects))
        #expect(model.newSessionProjectPath == path("atelier"))
        // A fresh list keeps a highlighted project that is still listed.
        press(model, Self.down)
        model.apply(.projects(Fixtures.projects))
        #expect(model.newSessionProjectPath == path("billing-api"))
        model.cancelNewSession()
        model.apply(.projects([]))
        #expect(model.newSessionProjectPath == path("billing-api"))
    }

    @Test func theLastUsedProjectIsPreselected() {
        let scratch = ScratchDefaults()
        let defaults = SessionDefaults(defaults: scratch.defaults)
        #expect(defaults.lastProjectPath == nil)
        let model = makeModel(defaults: defaults)
        model.beginNewSession()
        model.chooseProject(path("docs-site"))
        model.submitNewSession()
        #expect(defaults.lastProjectPath == path("docs-site"))

        model.beginNewSession()
        #expect(model.newSessionProjectPath == path("docs-site"))
        let next = makeModel(defaults: defaults)
        next.beginNewSession()
        #expect(next.newSessionProjectPath == path("docs-site"))

        // A remembered project the host no longer lists falls back to the first.
        defaults.save(lastProjectPath: "/gone")
        let stale = makeModel(defaults: defaults)
        stale.beginNewSession()
        #expect(stale.newSessionProjectPath == path("atelier"))
    }

    @Test func escapeCancelsFromAnyStep() {
        let model = makeModel()
        model.beginNewSession()
        model.goToNewSessionStep(.permissions)
        #expect(press(model, Self.escape))
        #expect(!model.isComposingSession)
        model.beginNewSession()
        #expect(model.newSessionStep == .project)
    }

    @Test func clicksAdvanceLikeReturn() {
        let model = makeModel()
        model.beginNewSession()
        ProjectChoice(model: model, project: model.projectChoices[2], isSelected: false).choose()
        #expect(model.newSessionProjectPath == path("docs-site"))
        #expect(model.newSessionStep == .permissions)
        PermissionModeSegment(model: model, mode: .bypass, isSelected: false).choose()
        #expect(model.newSessionPermissionMode == .bypass)
        #expect(model.newSessionStep == .name)
        NewSessionStepSection(model: model, step: .project, summary: nil) { EmptyView() }.select()
        #expect(model.newSessionStep == .project)
    }

    @Test func stepStatesAndLabels() {
        #expect(NewSessionStepState(.project, current: .permissions) == .done)
        #expect(NewSessionStepState(.permissions, current: .permissions) == .current)
        #expect(NewSessionStepState(.prompt, current: .permissions) == .upcoming)
        #expect(NewSessionMode.start.steps(showsAgent: false).map(\.title) == ["Project", "Permissions", "Name", "First prompt"])
        #expect(NewSessionStep.prompt.keyHint == "↩ start · ⇧↩ new line")
    }

    @Test func clickingIntoThePromptMakesItTheStep() {
        let model = makeModel()
        model.beginNewSession()
        model.promptFocusChanged(true)
        #expect(model.newSessionStep == .prompt)
        #expect(model.isEditingText)
        model.promptFocusChanged(false)
        #expect(!model.isEditingText)
        #expect(model.newSessionStep == .prompt)
    }

    @Test func thePanelTakesTheKeyboardOverALiveTerminal() {
        let model = makeModel()
        model.openLiveView(sessionId: Fixtures.sessions[0].id)
        model.handToTerminal()
        #expect(model.showsLiveTerminal)
        #expect(!press(model, "j"))
        model.beginNewSession()
        // It opens on the shown session's project at the prompt (spec §8a.6); the project step's keys.
        #expect(model.newSessionStep == .prompt)
        model.goToNewSessionStep(.project)
        #expect(press(model, "j"))
        #expect(model.newSessionProjectPath == path("billing-api"))
    }

    // MARK: Prompt editor

    /// The text view outlives its coordinator (the view goes while it resigns the keyboard).
    @Test func aFocusChangeAfterTheEditorIsGoneIsIgnored() {
        let model = makeModel()
        weak var gone: PromptEditorCoordinator?
        let textView = autoreleasepool {
            let editor = PromptEditorCoordinator(model: model)
            gone = editor
            return editor.textView
        }
        #expect(gone == nil)
        textView.onFocusChange?(true)
    }

    @Test func theEditorTurnsReturnTabAndEscapeIntoSteps() {
        let model = makeModel()
        model.beginNewSession()
        model.goToNewSessionStep(.prompt)
        let editor = PromptEditorCoordinator(model: model)
        let textView = editor.textView

        #expect(editor.perform(#selector(NSResponder.insertNewline(_:)), shift: true))
        #expect(textView.string == "\n")
        #expect(editor.textView(textView, doCommandBy: #selector(NSResponder.insertBacktab(_:))))
        #expect(model.newSessionStep == .name)
        #expect(editor.perform(#selector(NSResponder.insertTab(_:)), shift: false))
        #expect(model.newSessionStep == .prompt)
        #expect(!editor.perform(#selector(NSResponder.moveUp(_:)), shift: false))

        textView.string = "Tidy the docs"
        editor.textDidChange(Notification(name: NSText.didChangeNotification))
        #expect(model.newSessionPrompt == "Tidy the docs")
        #expect(editor.perform(#selector(NSResponder.insertNewline(_:)), shift: false))
        #expect(sent.all.last == .startSession(projectPath: path("atelier"), prompt: "Tidy the docs", permissionMode: .rules))
        #expect(!model.isComposingSession)

        // The model cleared the prompt; the editor follows.
        editor.sync(isActive: false)
        #expect(textView.string.isEmpty)
        editor.sync(isActive: false)
        #expect(textView.string.isEmpty)

        model.beginNewSession()
        #expect(editor.perform(#selector(NSResponder.cancelOperation(_:)), shift: false))
        #expect(!model.isComposingSession)
        model.beginNewSession()
        #expect(editor.perform(#selector(NSResponder.complete(_:)), shift: false))
        #expect(!model.isComposingSession)
    }

    @Test func theEditorTakesAndGivesBackTheKeyboard() {
        let model = makeModel()
        model.beginNewSession()
        let editor = PromptEditorCoordinator(model: model)
        // Outside a window there is nothing to move.
        PromptEditorCoordinator.syncFocus(editor.textView, isActive: true)

        let window = TestWindow(
            contentRect: CGRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered,
            defer: true)
        let scrollView = PromptEditor.scrollView(around: editor.textView)
        window.contentView?.addSubview(scrollView)
        PromptEditorCoordinator.syncFocus(editor.textView, isActive: false)
        #expect(window.firstResponder !== editor.textView)

        editor.sync(isActive: true)
        #expect(window.firstResponder === editor.textView)
        #expect(model.newSessionStep == .prompt)
        #expect(model.isEditingText)
        editor.sync(isActive: true)
        #expect(window.firstResponder === editor.textView)

        editor.sync(isActive: false)
        #expect(window.firstResponder !== editor.textView)
        #expect(!model.isEditingText)
    }

    @Test func theDefaultsRememberTheLastProject() {
        let scratch = ScratchDefaults()
        let defaults = SessionDefaults(defaults: scratch.defaults)
        defaults.save(lastProjectPath: "/p")
        #expect(defaults.lastProjectPath == "/p")
        #expect(scratch.defaults.string(forKey: SessionDefaults.lastProjectKey) == "/p")
    }
}
