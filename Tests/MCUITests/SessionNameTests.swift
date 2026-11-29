import AppKit
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// W4-NAME in the client: how a named session reads everywhere, renaming it from its header
/// (click, "…" menu, ⌘⇧R, context menus), and naming it as it starts.
@MainActor
struct SessionNameModelTests {
    typealias S = SwitchFixtures
    let sent = SentMessages()

    func model(titles: [String: String] = [:]) -> AppModel {
        let sent = sent
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.onSend = { sent.record($0) }
        model.apply(.connected)
        let sessions = S.sessions.map { session in titles[session.id].map { session.with(title: $0) } ?? session }
        model.apply(.event(seq: 1, .snapshot(sessions: sessions, pending: [])))
        model.apply(.projects(Fixtures.projects))
        return model
    }

    func row(_ model: AppModel, _ id: String) throws -> SessionRowModel {
        try #require(model.sessionRows.first { $0.id == id })
    }

    var renames: [ClientMessage] {
        sent.all.filter { if case .renameSession = $0 { true } else { false } }
    }

    // MARK: How a name reads

    @Test func aTitleReplacesTheNameAndKeepsTheHandle() throws {
        let model = model(titles: ["s-7f3a": "Gallery \u{1B}[1mgrid"])
        let named = try row(model, "s-7f3a")
        #expect(named.title == "Gallery grid")
        #expect(named.name == "Gallery grid")
        #expect(named.shortName == "Gallery grid")
        #expect(named.handle == "atelier-7f3a")
        #expect(named.shortHandle == "7f3a")
        #expect(named.rawName == "atelier-7f3a")
        let plain = try row(model, "s-a111")
        #expect(plain.title == nil && plain.name == "atelier-a111" && plain.shortName == "a111")
        #expect(SidebarSessionLook.tooltip(for: named) == "Gallery grid · Claude · waiting on you")
        // Nothing printable left is no name.
        let hidden = SessionRowModel(S.sessions[0].with(title: "\u{200B}"))
        #expect(hidden.title == nil && hidden.name == "atelier-7f3a")
        #expect(SessionNameStyle.font(named, mono: Typography.mono, text: Typography.title) == Typography.title)
        #expect(SessionNameStyle.font(plain, mono: Typography.mono, text: Typography.title) == Typography.mono)
        #expect(SessionNameStyle.truncation(named) == .tail)
        #expect(SessionNameStyle.truncation(plain) == .middle)
    }

    @Test func cardsNotificationsDashboardAndSupervisorUseTheTitle() throws {
        let model = model(titles: ["s-7f3a": "Gallery grid"])
        model.apply(.event(seq: 2, .decisionCreated(Fixtures.decision(
            1, session: "s-7f3a", headline: "Run tests", detail: "npm test", age: 5))))
        #expect(model.cards.first?.sessionName == "Gallery grid")
        let titled = S.sessions[0].with(title: "Gallery grid")
        let input = AttentionDerivation.Input(
            sessions: [titled], cards: [], now: Fixtures.now, stuckAfter: 600, signals: AttentionSignals())
        #expect(AttentionDerivation.items(input).first?.sessionName == "Gallery grid")
        #expect(DashboardModel.row(titled, load: nil, usage: nil).name == "Gallery grid")
        let context = SupervisorContextBuilder.session(titled, rows: [], plan: [])
        #expect(context.item == "Gallery grid")
        #expect(context.excerpt.contains("Session: Gallery grid"))
        #expect(SupervisorContextBuilder.sessions([titled]).excerpt.contains("- Gallery grid · "))
        let record = Fixtures.decision(1, session: "s-7f3a", headline: "h", detail: "ls", age: 1)
        #expect(SupervisorContextBuilder.decision(record, session: titled).excerpt.contains("Session: Gallery grid in atelier"))
    }

    // MARK: Renaming

    @Test func theHeaderRenamesTheShownSession() throws {
        let model = model(titles: ["s-7f3a": "Old"])
        model.openLiveView(sessionId: "s-7f3a")
        model.beginRename(sessionId: "s-7f3a")
        #expect(model.renamingSessionId == "s-7f3a")
        #expect(model.renameDraft == "Old")
        model.renameDraft = "  Gallery   grid "
        model.commitRename()
        #expect(model.renamingSessionId == nil)
        #expect(renames == [.renameSession(sessionId: "s-7f3a", title: "Gallery grid")])

        // Clearing sends nil; an unchanged name sends nothing.
        model.beginRename(sessionId: "s-7f3a")
        model.renameDraft = "Old"
        model.commitRename()
        model.beginRename(sessionId: "s-7f3a")
        model.renameDraft = " "
        model.commitRename()
        #expect(renames.last == .renameSession(sessionId: "s-7f3a", title: nil))
        #expect(renames.count == 2)
        model.commitRename()
        #expect(renames.count == 2)
    }

    @Test func aNameTheHostWouldRefuseKeepsTheFieldOpen() {
        let model = model()
        model.openLiveView(sessionId: "s-a111")
        model.beginRename(sessionId: "s-a111")
        model.renameDraft = String(repeating: "x", count: SessionTitle.maxLength + 1)
        model.commitRename()
        #expect(model.renameError == SessionTitle.tooLong.message)
        #expect(model.renamingSessionId == "s-a111")
        model.renameDraft = "ok"
        #expect(model.renameError == nil)
        model.cancelRename()
        #expect(model.renamingSessionId == nil)
        #expect(renames.isEmpty)
    }

    @Test func aContextMenuOpensTheSessionAndItsField() {
        let model = model()
        model.show(.inbox)
        model.beginRename(sessionId: "s-b222")
        #expect(model.isShowingSession && model.selection.sessionId == "s-b222")
        #expect(model.renamingSessionId == "s-b222")
        // Another session drops the field.
        model.switchToSession("s-a111")
        #expect(model.renamingSessionId == nil)
        model.beginRename(sessionId: "nope")
        #expect(model.renamingSessionId == nil)
    }

    @Test func commandShiftRAndEscape() {
        let model = model()
        #expect(KeyMap.intent(for: KeyInput(key: "R", modifiers: [.command, .shift])) == .renameSession)
        #expect(KeyMap.intent(for: KeyInput(key: "r", modifiers: [.command, .shift])) == .renameSession)
        #expect(!model.perform(.renameSession))
        model.openLiveView(sessionId: "s-a111")
        #expect(model.handle(KeyInput(key: "R", modifiers: [.command, .shift])))
        #expect(model.renamingSessionId == "s-a111")
        model.setEditing(.sessionName, true)
        #expect(model.isTextInputFocused && !model.rootTakesKeyboard)
        // Plain letters are the field's.
        #expect(!model.handle(KeyInput(key: "j", modifiers: [])))
        #expect(model.handle(KeyInput(key: KeyEquivalent.escape.character, modifiers: [])))
        #expect(model.renamingSessionId == nil)
        // The keyboard goes back where it was: the session's composer.
        #expect(!model.isEditingText)
        #expect(model.isComposerFocused)
    }

    @Test func goneSessionsAndNoConnection() {
        let model = model()
        model.openLiveView(sessionId: "s-a111")
        model.retire(sessionId: "s-a111")
        model.beginRename(sessionId: "s-a111")
        #expect(model.renamingSessionId == nil)
        #expect(!model.perform(.renameSession))
        model.renameSession(sessionId: "s-a111", title: "x")
        #expect(renames.isEmpty)
        // An "unknown session" answer about a session that went is not shown.
        model.noteBack("s-a111")
        model.renameSession(sessionId: "s-a111", title: "x")
        #expect(renames.count == 1)
        model.noteGone(["s-a111"])
        model.apply(.error(AppModel.unknownSession))
        #expect(model.toast == nil)

        model.apply(.reconnecting(attempt: 1))
        model.renameSession(sessionId: "s-b222", title: "x")
        #expect(renames.count == 1)
        #expect(model.toast?.message == "Not connected: the session keeps its name")
        model.renameSession(sessionId: "nope", title: "x")
    }

    @Test func theMenuCommandRenames() async throws {
        let rig = try ShellRig()
        rig.store.save(role: .both, clientConfig: nil)
        let model = S.model()
        let shell = AppShell(environment: rig.environment(), model: model)
        model.openLiveView(sessionId: "s-a111")
        CommandActions(shell: shell).renameSession()
        #expect(model.renamingSessionId == "s-a111")
        await shell.shutdown()
    }
}

/// The views that name a session: the header's field and name, the "…" menu, the context
/// menus, and the AppKit field under them.
@MainActor
struct SessionNameViewTests {
    typealias S = SwitchFixtures

    func row(_ model: AppModel, _ id: String) throws -> SessionRowModel {
        try #require(model.sessionRows.first { $0.id == id })
    }

    @Test func theHeaderNameMenusAndContextMenusStartRenaming() throws {
        let model = S.model()
        model.openLiveView(sessionId: "s-7f3a")
        let session = try row(model, "s-7f3a")
        SessionNameSwitcher(model: model, session: session, siblings: []).rename()
        #expect(model.renamingSessionId == "s-7f3a")
        model.cancelRename()
        #expect(SessionNameSwitcher.renameHelp("atelier-7f3a") == "atelier-7f3a · click to rename (⌘⇧R)")

        SessionMoreButton(model: model, session: session, isLocal: true).rename()
        #expect(model.renamingSessionId == "s-7f3a")
        model.cancelRename()

        let card = SessionRow(model: model, row: try row(model, "s-b222"), isSelected: false).menu()
        _ = card.body
        card.rename()
        #expect(model.renamingSessionId == "s-b222")
        let line = SidebarSessionRow(model: model, row: try row(model, "s-a111"), isSelected: false, isExpanded: true).menu()
        line.rename()
        #expect(model.renamingSessionId == "s-a111")

        var renamed = false
        let menu = SessionMoreMenu(
            reviewTitle: "Review", portsTitle: "Ports", onReview: {}, onPorts: {}, onArtifacts: {},
            onRename: { renamed = true })
        menu.onRename?()
        #expect(renamed)
    }

    @Test func theRenameFieldSavesOnReturnAndWhenLeft() throws {
        let sent = SentMessages()
        let model = S.model()
        model.onSend = { sent.record($0) }
        model.openLiveView(sessionId: "s-a111")
        model.beginRename(sessionId: "s-a111")
        let field = SessionRenameField(model: model, session: try row(model, "s-a111"))
        field.focus(true)
        #expect(model.isTextInputFocused)
        field.change("Header polish")
        #expect(model.renameDraft == "Header polish")
        field.actions.onChange("Header")
        field.focus(false)
        #expect(sent.all.last == .renameSession(sessionId: "s-a111", title: "Header"))
        let count = sent.all.count
        // Gone already (Return or Escape): leaving saves nothing more.
        field.focus(false)
        #expect(sent.all.count == count)
        #expect(!model.isEditingText)

        // A refused name keeps the field, with the reason under it.
        model.beginRename(sessionId: "s-a111")
        model.renameDraft = "a\tb"
        model.commitRename()
        let refused = SessionRenameField(model: model, session: try row(model, "s-a111"))
        #expect(renderPNG(NSHostingController(rootView: refused), size: CGSize(width: 320, height: 80)) != nil)
    }

    /// In a real window: the header's field takes the keyboard as it appears, typed letters
    /// are the name's (never shortcuts), Return saves.
    @Test func theHeaderFieldTakesTheKeyboardAndReturnSaves() async throws {
        let sent = SentMessages()
        let model = S.model()
        model.onSend = { sent.record($0) }
        model.openLiveView(sessionId: "s-a111")
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 980, height: 120), styleMask: [.titled], backing: .buffered,
            defer: true)
        let header = SessionHeader(model: model, session: try row(model, "s-a111"), isEnded: false)
        window.contentView = NSHostingView(rootView: header)
        #expect(model.handle(KeyInput(key: "r", modifiers: [.command, .shift])))
        window.contentView = NSHostingView(rootView: header)
        window.contentView?.layoutSubtreeIfNeeded()
        var field: NSTextField?
        for _ in 0..<500 where field?.currentEditor() == nil {
            try? await Task.sleep(for: .milliseconds(10))
            field = Self.find(NSTextField.self, in: window.contentView)
        }
        let found = try #require(field)
        #expect(found.currentEditor() != nil)
        #expect(model.isTextInputFocused)
        for (character, code) in [("j", UInt16(38)), ("k", 40)] {
            window.sendEvent(try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: character, charactersIgnoringModifiers: character, isARepeat: false,
                keyCode: code)))
        }
        #expect(model.renameDraft == "jk")
        window.sendEvent(try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)))
        #expect(sent.all.last == .renameSession(sessionId: "s-a111", title: "jk"))
        #expect(model.renamingSessionId == nil)
    }

    static func find<View: NSView>(_ type: View.Type, in view: NSView?) -> View? {
        guard let view else { return nil }
        return view as? View ?? view.subviews.lazy.compactMap { find(type, in: $0) }.first
    }

    @Test func theNameFieldTurnsKeysIntoActions() {
        var log: [String] = []
        let actions = NameFieldActions(
            onChange: { log.append("change " + $0) }, onSubmit: { log.append("submit") },
            onCancel: { log.append("cancel") }, onStep: { log.append("step \($0)") },
            onFocus: { log.append("focus \($0)") })
        let coordinator = NameFieldCoordinator(actions: actions)
        #expect(coordinator.perform(#selector(NSResponder.insertNewline(_:))))
        #expect(coordinator.perform(#selector(NSResponder.cancelOperation(_:))))
        #expect(coordinator.perform(#selector(NSResponder.insertTab(_:))))
        #expect(coordinator.control(
            coordinator.field, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertBacktab(_:))))
        #expect(!coordinator.perform(#selector(NSResponder.moveUp(_:))))
        coordinator.field.stringValue = "abc"
        coordinator.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        coordinator.controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification))
        #expect(log == ["submit", "cancel", "step 1", "step -1", "change abc", "focus false"])

        // Without a step action Tab is AppKit's.
        coordinator.actions = NameFieldActions(onChange: { _ in }, onSubmit: {}, onCancel: {}, onStep: nil)
        #expect(!coordinator.perform(#selector(NSResponder.insertTab(_:))))
        coordinator.actions.onFocus(true)
    }

    @Test func theNameFieldTakesAndGivesBackTheKeyboard() async throws {
        var focus: [Bool] = []
        let coordinator = NameFieldCoordinator(actions: NameFieldActions(
            onChange: { _ in }, onSubmit: {}, onCancel: {}, onStep: nil, onFocus: { focus.append($0) }))
        // Outside a window there is nothing to move.
        coordinator.sync(text: "a", placeholder: "p", isActive: true)
        #expect(coordinator.field.stringValue == "a" && coordinator.field.placeholderString == "p")
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 300, height: 100), styleMask: [.titled], backing: .buffered,
            defer: true)
        window.contentView?.addSubview(coordinator.field)
        coordinator.sync(text: "a", placeholder: "p", isActive: true)
        #expect(coordinator.isFocused)
        #expect(focus == [true])
        coordinator.sync(text: "a", placeholder: "p", isActive: true)
        #expect(focus == [true])
        coordinator.sync(text: "b", placeholder: "p", isActive: false)
        #expect(!coordinator.isFocused)
        #expect(coordinator.field.stringValue == "b")
        coordinator.sync(text: "b", placeholder: "p", isActive: false)
        _ = NameField(text: "", placeholder: "", isActive: false, actions: coordinator.actions).makeCoordinator()
    }
}

/// Naming a session as it starts: New session's optional Name step, and the supervisor
/// picker's prefilled name.
@MainActor
struct SessionNameStartTests {
    let sent = SentMessages()

    func makeModel() -> AppModel {
        let sent = sent
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.onSend = { sent.record($0) }
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        model.apply(.projects(Fixtures.projects))
        return model
    }

    var starts: [ClientMessage] {
        sent.all.filter { if case .startSession = $0 { true } else { false } }
    }

    @Test func returnWalksThroughTheNameStep() {
        let model = makeModel()
        model.beginNewSession()
        model.confirmNewSessionStep()
        #expect(model.newSessionStep == .permissions)
        model.confirmNewSessionStep()
        #expect(model.newSessionStep == .name)
        #expect(NewSessionStep.name.title == "Name")
        #expect(NewSessionStep.name.keyHint == "optional · ↩ next · ⌘↩ start")
        #expect(NewSessionKeyMap.key(for: KeyInput(key: "j", modifiers: []), step: .name, isTyping: false) == nil)
        // Its letters are the field's, never the panel's.
        #expect(!model.handle(KeyInput(key: "j", modifiers: [])))
        model.newSessionPermissionMode = .acceptEdits
        model.newSessionName = "Billing retries"
        // Return in the Name step moves on to the prompt; Return there starts the session, named.
        NewSessionNameField(model: model).actions.onSubmit()
        #expect(model.newSessionStep == .prompt)
        #expect(starts.isEmpty)
        model.confirmNewSessionStep()
        #expect(starts.last == .startSession(
            projectPath: "/Users/me/code/atelier", prompt: nil, permissionMode: .acceptEdits, title: "Billing retries"))
        #expect(!model.isComposingSession)
        #expect(model.newSessionName.isEmpty)
    }

    @Test func aNameTheHostWouldRefuseIsExplainedInItsStep() {
        let model = makeModel()
        model.beginNewSession()
        model.newSessionName = "two\nlines"
        model.submitNewSession()
        #expect(model.newSessionStep == .name)
        #expect(model.newSessionNameError == SessionTitle.control.message)
        #expect(starts.isEmpty)
        model.newSessionName = "fine"
        #expect(model.newSessionNameError == nil)
        model.nameFocusChanged(true)
        #expect(model.isTextInputFocused)
        model.goToNewSessionStep(.project)
        model.nameFocusChanged(false)
        #expect(model.newSessionStep == .project)
        #expect(!model.isTextInputFocused)
    }

    @Test func returnInTheNameStepChecksTheNameFirst() {
        let model = makeModel()
        model.beginNewSession()
        model.goToNewSessionStep(.name)
        model.newSessionName = "two\nlines"
        model.confirmNewSessionStep()
        #expect(model.newSessionStep == .name)
        #expect(model.newSessionNameError == SessionTitle.control.message)
        model.newSessionName = "Billing"
        model.confirmNewSessionStep()
        #expect(model.newSessionStep == .prompt)
    }

    @Test(arguments: [NewSessionStep.name, .prompt])
    func commandReturnStartsFromTheNameAndThePrompt(step: NewSessionStep) {
        let model = makeModel()
        model.beginNewSession()
        model.goToNewSessionStep(step)
        model.newSessionName = "Billing"
        #expect(model.handle(KeyInput(key: KeyEquivalent.return.character, modifiers: .command)))
        #expect(starts.last == .startSession(
            projectPath: "/Users/me/code/atelier", prompt: nil, permissionMode: .rules, title: "Billing"))
        #expect(!model.isComposingSession)
    }

    @Test func theNameFieldsActions() {
        let model = makeModel()
        model.beginNewSession()
        model.goToNewSessionStep(.name)
        let field = NewSessionNameField(model: model)
        field.change("Docs")
        #expect(model.newSessionName == "Docs")
        field.step(1)
        #expect(model.newSessionStep == .prompt)
        field.actions.onFocus(true)
        #expect(model.newSessionStep == .name)
        field.cancel()
        #expect(!model.isComposingSession)
        #expect(NewSessionSheet(model: model).summary(for: .name) == nil)
        model.beginNewSession()
        model.newSessionName = "Docs"
        #expect(NewSessionSheet(model: model).summary(for: .name) == "Docs")
        NewSessionSheet(model: model).endEditing()
    }

    @Test func thePickerNameIsTheIdeasTitleAndEditable() throws {
        typealias F = ProjectFixtures
        let model = Models.projectPage(state: F.state(thread: F.threadWithProposal + [F.proposal(3, idea: nil)]))
        let sent = sent
        model.onSend = { sent.record($0) }
        let page = try #require(model.projectPage)
        model.openStartPicker(.message(Fixtures.id(203)))
        #expect(page.startName.isEmpty)
        model.openStartPicker(.idea(Fixtures.id(102)))
        #expect(page.startName == "Should ended sessions stay listed for a day?")
        let field = StartNameField(model: model)
        field.write(String(repeating: "n", count: 80))
        #expect(field.read().count == SessionTitle.maxLength)
        field.write("Ended sessions")
        field.reportFocus()
        // While the name is typed, digits are the name's, not a mode.
        model.setEditing(.startName, true)
        #expect(!model.handleShownStartKey(KeyInput(key: "1", modifiers: []), target: .idea(Fixtures.id(102))))
        field.endEditing()
        model.startShown(.idea(Fixtures.id(102)), mode: .rules)
        guard case .startSession(_, _, _, _, _, _, _, _, _, let title)? = starts.last else {
            Issue.record("no start")
            return
        }
        #expect(title == "Ended sessions")
        #expect(page.startName.isEmpty)

        // A name the host would refuse starts the session unnamed.
        model.openStartPicker(.message(Fixtures.id(202)))
        page.startName = "a\tb"
        model.startShown(.message(Fixtures.id(202)), mode: .rules)
        guard case .startSession(_, _, _, _, _, _, _, _, _, let refused)? = starts.last else {
            Issue.record("no start")
            return
        }
        #expect(refused == nil)

        model.openStartPicker(.message(Fixtures.id(203)))
        field.cancel()
        #expect(page.startPicker == nil)
        #expect(StartNameField(model: AppModel()).read().isEmpty)
        StartNameField(model: AppModel()).write("x")
    }
}
