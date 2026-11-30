import AppKit
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// The palette's field and rows, the argument sheet's and output's buttons, the editor's
/// caret after a completion, and ⌘K from the menu.
@MainActor
@Suite(.testWindows, .timeLimit(.minutes(15)))
struct CommandPaletteViewTests {
    static let id = CommandPaletteTests.id

    func model() -> AppModel {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        model.apply(.sessionCatalog(CommandPaletteTests.claude))
        model.selection.area = .sessions
        model.selection.sessionId = Self.id
        return model
    }

    // MARK: Field

    final class FieldLog {
        var changes: [String] = []
        var submits = 0
        var cancels = 0
        var moves: [Int] = []

        func actions(moves takesMoves: Bool = true) -> PaletteFieldActions {
            PaletteFieldActions(
                onChange: { self.changes.append($0) }, onSubmit: { self.submits += 1 }, onCancel: { self.cancels += 1 },
                onMove: takesMoves ? { self.moves.append($0) } : nil)
        }
    }

    @Test func theFieldsKeysGoToTheirActions() {
        let log = FieldLog()
        let coordinator = PaletteField(text: "", placeholder: "p", actions: log.actions()).makeCoordinator()
        #expect(coordinator.perform(#selector(NSResponder.insertNewline(_:))))
        #expect(coordinator.perform(#selector(NSResponder.cancelOperation(_:))))
        #expect(coordinator.perform(#selector(NSResponder.moveUp(_:))))
        #expect(coordinator.perform(#selector(NSResponder.moveDown(_:))))
        // Tab and Shift-Tab stay in the palette and do nothing.
        #expect(coordinator.perform(#selector(NSResponder.insertTab(_:))))
        #expect(coordinator.perform(#selector(NSResponder.insertBacktab(_:))))
        #expect(log.submits == 1 && log.cancels == 1 && log.moves == [-1, 1])
        #expect(coordinator.control(coordinator.field, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline(_:))))
        // Without a move action the arrows stay the field's own.
        coordinator.actions = log.actions(moves: false)
        #expect(!coordinator.perform(#selector(NSResponder.moveDown(_:))))
    }

    func keyEvent(_ characters: String, flags: NSEvent.ModifierFlags = [], repeating: Bool = false, code: UInt16 = 0) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: repeating, keyCode: code)!
    }

    /// ←/→ move the sheet's target only while its field is empty; a held Return submits once.
    @Test func sideArrowsAndHeldReturn() {
        let log = FieldLog()
        var sides: [Int] = []
        var actions = log.actions(moves: false)
        actions.onSide = { sides.append($0) }
        let left = #selector(NSResponder.moveLeft(_:)), right = #selector(NSResponder.moveRight(_:))
        #expect(PaletteKeys.perform(left, actions: actions, isEmpty: true, isRepeat: false))
        #expect(PaletteKeys.perform(right, actions: actions, isEmpty: true, isRepeat: false))
        #expect(!PaletteKeys.perform(right, actions: actions, isEmpty: false, isRepeat: false))
        #expect(!PaletteKeys.perform(left, actions: log.actions(moves: false), isEmpty: true, isRepeat: false))
        #expect(sides == [-1, 1])
        #expect(PaletteKeys.perform(#selector(NSResponder.insertNewline(_:)), actions: actions, isEmpty: true, isRepeat: true))
        #expect(log.submits == 0)
        let coordinator = PaletteFieldCoordinator(actions: actions)
        coordinator.isRepeat = { true }
        #expect(coordinator.perform(#selector(NSResponder.insertNewline(_:))))
        #expect(log.submits == 0)
    }

    @Test func onlyCommandDigitsAreTargetKeys() {
        #expect(PaletteKeys.digit(of: keyEvent("2", flags: .command)) == 2)
        #expect(PaletteKeys.digit(of: keyEvent("2")) == nil)
        #expect(PaletteKeys.digit(of: keyEvent("2", flags: [.command, .shift])) == nil)
        #expect(PaletteKeys.digit(of: keyEvent("0", flags: .command)) == nil)
        #expect(PaletteKeys.digit(of: keyEvent("k", flags: .command)) == nil)
        let mouse = NSEvent.mouseEvent(
            with: .leftMouseDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0, context: nil,
            eventNumber: 0, clickCount: 1, pressure: 1)!
        #expect(PaletteKeys.digit(of: mouse) == nil)
        #expect(!PaletteKeys.isRepeat(nil) && !PaletteKeys.isRepeat(mouse))
        #expect(PaletteKeys.isRepeat(keyEvent("\r", repeating: true)) && !PaletteKeys.isRepeat(keyEvent("\r")))
    }

    @Test func theFieldTakesCommandDigitsOnlyWhenAsked() {
        let log = FieldLog()
        var digits: [Int] = []
        var actions = log.actions()
        actions.onDigit = { digits.append($0) }
        let coordinator = PaletteFieldCoordinator(actions: actions)
        #expect(coordinator.field.performKeyEquivalent(with: keyEvent("3", flags: .command)))
        coordinator.actions = log.actions()
        coordinator.sync(text: "", placeholder: "")
        #expect(!coordinator.field.performKeyEquivalent(with: keyEvent("3", flags: .command)))
        #expect(digits == [3])
    }

    /// Clicking elsewhere ends the field's editing: the palette closes.
    @Test func theFieldLosingTheKeyboardClosesThePalette() {
        let log = FieldLog()
        var ended = 0
        var actions = log.actions()
        actions.onEnd = { ended += 1 }
        let coordinator = PaletteFieldCoordinator(actions: actions)
        coordinator.controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification))
        coordinator.actions = log.actions()
        coordinator.controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification))
        #expect(ended == 1)
    }

    /// The review sheet on "Uncommitted" has no field: the catcher holds the keyboard.
    @Test func theKeyCatcherHoldsTheKeyboardWithoutAField() {
        let window = TestWindow(contentRect: CGRect(x: 0, y: 0, width: 300, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
        let log = FieldLog()
        var sides: [Int] = []
        var digits: [Int] = []
        var actions = log.actions()
        actions.onSide = { sides.append($0) }
        actions.onDigit = { digits.append($0) }
        let catcher = KeyCatcher(actions: actions)
        let view = KeyCatcherView()
        view.actions = actions
        window.contentView?.addSubview(view)
        #expect(window.firstResponder === view && view.acceptsFirstResponder)
        view.keyDown(with: keyEvent("\r", code: 36))
        view.keyDown(with: keyEvent("\r", repeating: true, code: 36))
        view.keyDown(with: keyEvent(String(UnicodeScalar(NSRightArrowFunctionKey)!), code: 124))
        view.keyDown(with: keyEvent("x", code: 7))
        view.doCommand(by: #selector(NSResponder.moveWordForward(_:)))
        #expect(view.performKeyEquivalent(with: keyEvent("4", flags: .command)))
        #expect(!view.performKeyEquivalent(with: keyEvent("k", flags: .command)))
        #expect(log.submits == 1 && sides == [1] && digits == [4] && log.changes.isEmpty)
        view.actions = nil
        view.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        #expect(!view.performKeyEquivalent(with: keyEvent("4", flags: .command)))
        #expect(log.submits == 1)
        _ = catcher
        view.removeFromSuperview()
    }

    @Test func theBackdropClosesOnlyWhileInUse() {
        var taps = 0
        CommandBackdropView(backdrop: CommandBackdrop(sessionId: "s", generation: 1)) { taps += 1 }.tap()
        CommandBackdropView(backdrop: CommandBackdrop(sessionId: "s", lingering: true, generation: 1)) { taps += 1 }.tap()
        #expect(taps == 1)
        // Dimmed while in use, all but clear while it lingers.
        #expect(CommandBackdropView.opacity(CommandBackdrop(sessionId: "s", generation: 1)) == 0.12)
        #expect(CommandBackdropView.opacity(CommandBackdrop(sessionId: "s", lingering: true, generation: 1)) < 0.01)
        #expect(CommandMotion.animation(reduceMotion: true) != CommandMotion.animation(reduceMotion: false))
        _ = CommandMotion.transition(reduceMotion: true)
        _ = CommandMotion.transition(reduceMotion: false)
        #expect(CommandPaletteView.moreText(20) == "20 more. Keep typing to narrow the list.")
    }

    @Test func theSheetsKeysChooseTargetsOnlyInAReview() {
        let model = model()
        model.perform(.needsArgument(.review), sessionId: Self.id)
        let review = CommandArgumentSheet(request: model.commandArgument!, actions: ArgumentActions(model: model))
        review.keys.onSide?(1)
        #expect(model.commandArgument?.review == .baseBranch)
        review.keys.onDigit?(4)
        #expect(model.commandArgument?.review == .custom)
        model.cancelArgument()
        model.perform(.needsArgument(.goal), sessionId: Self.id)
        let goal = CommandArgumentSheet(request: model.commandArgument!, actions: ArgumentActions(model: model))
        #expect(goal.keys.onSide == nil && goal.keys.onDigit == nil)
    }

    @Test func theFieldShowsTheModelsTextAndReportsTyping() {
        let log = FieldLog()
        let coordinator = PaletteFieldCoordinator(actions: log.actions())
        coordinator.sync(text: "con", placeholder: "Find")
        #expect(coordinator.field.stringValue == "con" && coordinator.field.placeholderString == "Find")
        coordinator.sync(text: "con", placeholder: "Find")
        coordinator.field.stringValue = "cont"
        coordinator.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        #expect(log.changes == ["cont"])
    }

    /// Spec §8a.1: the field has the keyboard the moment it is in a window, so keys typed
    /// while the palette appears land in it.
    @Test func theFieldTakesTheKeyboardWhenItAppears() {
        let window = TestWindow(contentRect: CGRect(x: 0, y: 0, width: 300, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
        let field = KeyboardTakingField(string: "")
        window.contentView?.addSubview(field)
        #expect(window.firstResponder === field.currentEditor())
        field.removeFromSuperview()
    }

    // MARK: Rows

    @Test func aRowSaysWhatItDoes() {
        let rows = CommandPalette.rows(catalog: CommandPaletteTests.claude, agent: .claude, query: "", limit: 500)
        let row = { (title: String) in rows.first { $0.title == title }! }
        #expect(PaletteRowView.badge(for: row("/config"))?.text == "Changes your Claude settings")
        #expect(PaletteRowView.badge(for: row("/config"))?.isCaution == true)
        #expect(PaletteRowView.badge(for: row("/login"))?.text == "Opens a terminal")
        #expect(PaletteRowView.badge(for: row("/review"))?.text == "Asks for details")
        #expect(PaletteRowView.badge(for: row("/context")) == nil)
        #expect(PaletteRowView.accessibilityText(for: row("/login"))
            == "/login, Sign in, Opens a terminal, Signing in is an interactive browser flow in a terminal.")
        #expect(PaletteRowView.reason(for: row("/context")) == nil)
        #expect(CommandPaletteView.startsSection(at: 0, in: rows))
        #expect(!CommandPaletteView.startsSection(at: 1, in: rows))
        var chosen: [Int] = []
        PaletteRowView(row: rows[3], index: 3, isHighlighted: false) { chosen.append($0) }.choose()
        #expect(chosen == [3])
    }

    @Test func thePalettesActionsAreTheModels() {
        let model = model()
        model.togglePalette()
        let actions = PaletteActions(model: model)
        actions.setQuery("mcp")
        #expect(model.palette?.query == "mcp")
        actions.move(1)
        actions.chooseHighlighted()
        #expect(model.palette == nil)
        model.togglePalette()
        actions.choose(0)
        model.togglePalette()
        // A palette's own field closes it; one from an earlier opening (a late report as it
        // went) leaves a palette opened since alone.
        actions.close()
        #expect(model.palette != nil)
        PaletteActions(model: model).close()
        #expect(model.palette == nil)
        model.closePalette(opening: nil)
    }

    @Test func theSheetsAndOutputsActionsAreTheModels() {
        let model = model()
        model.perform(.needsArgument(.review), sessionId: Self.id)
        let sheet = ArgumentActions(model: model)
        sheet.choose(.commit)
        sheet.setText("a1b2")
        #expect(model.commandArgument?.review == .commit && model.commandArgument?.text == "a1b2")
        sheet.submit()
        #expect(model.commandArgument == nil)
        model.perform(.needsArgument(.goal), sessionId: Self.id)
        sheet.cancel()
        #expect(model.commandArgument == nil)
        model.apply(.commandOutput(sessionId: Self.id, command: .review, output: .done))
        let output = OutputActions(model: model, sessionId: Self.id)
        #expect(model.commandOutputs[Self.id] != nil)
        output.dismiss()
        #expect(model.commandOutputs[Self.id] == nil)
    }

    @Test func theMenuCommandOpensThePaletteAndCommandKIsItsKey() async throws {
        #expect(KeyMap.intent(for: KeyInput(key: "k", modifiers: .command)) == .openPalette)
        let rig = try ShellRig()
        rig.store.save(role: .both, clientConfig: nil)
        let model = SwitchFixtures.model()
        let shell = AppShell(environment: rig.environment(), model: model)
        model.openLiveView(sessionId: "s-a111")
        CommandActions(shell: shell).openPalette()
        #expect(model.palette?.sessionId == "s-a111")
        await shell.shutdown()
    }

    @Test func theMenuCommandOpensTheAgentsView() async throws {
        let rig = try ShellRig()
        rig.store.save(role: .both, clientConfig: nil)
        let model = SwitchFixtures.model()
        let shell = AppShell(environment: rig.environment(), model: model)
        model.openLiveView(sessionId: "s-a111")
        CommandActions(shell: shell).openAgents()
        #expect(model.agentsView.open?.sessionId == "s-a111")
        await shell.shutdown()
    }

    // MARK: Output

    final class Opener: URLOpening, @unchecked Sendable {
        var opened: [URL] = []

        func open(_ url: URL) -> Bool {
            opened.append(url)
            return true
        }
    }

    func outputView(_ output: CommandOutput, opener: Opener, pasteboard: NSPasteboard) -> CommandOutputView {
        CommandOutputView(
            output: ShownCommandOutput(command: .mcpLogin, output: output), actions: OutputActions(model: model(), sessionId: Self.id),
            opener: opener, pasteboard: pasteboard)
    }

    /// A link is never opened by itself: only Open does, and only for http(s).
    @Test func aLinkIsCopiedOrOpenedOnlyWhenAsked() {
        let opener = Opener()
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("octopod-test-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        let link = outputView(.openURL("https://example.com/sign-in?code=1"), opener: opener, pasteboard: pasteboard)
        #expect(opener.opened.isEmpty)
        link.copy()
        #expect(pasteboard.string(forType: .string) == "https://example.com/sign-in?code=1")
        link.open()
        #expect(opener.opened == [URL(string: "https://example.com/sign-in?code=1")!])
        let script = outputView(.openURL("javascript:alert(1)"), opener: opener, pasteboard: pasteboard)
        script.open()
        let text = outputView(.text("not a link"), opener: opener, pasteboard: pasteboard)
        text.copy()
        text.open()
        #expect(opener.opened.count == 1)
        #expect(pasteboard.string(forType: .string) == "https://example.com/sign-in?code=1")
    }

    @Test func theOutputsTextReadsWell() {
        #expect(CommandOutputView.cells(ShownCommandOutput.McpRow(name: "github", state: "Connected", tools: 3))
            == ["github", "Connected", "3 tools"])
        #expect(CommandOutputView.cells(ShownCommandOutput.McpRow(name: "x", state: "Off", tools: nil)) == ["x", "Off", ""])
    }

    /// A long answer scrolls inside a capped height; a short one takes only its own.
    @Test func anAnswerIsAsTallAsItsTextUpToTheCap() {
        func height(_ output: CommandOutput) -> CGFloat {
            let view = CommandOutputView(
                output: ShownCommandOutput(command: .status, output: output), actions: OutputActions(model: model(), sessionId: Self.id))
            return NSHostingView(rootView: view.frame(width: 600)).fittingSize.height
        }
        let short = height(.text("one line"))
        let long = height(.text(Array(repeating: "line", count: 400).joined(separator: "\n")))
        #expect(short < 100)
        #expect(long > CommandOutputView.maxHeight && long < CommandOutputView.maxHeight + 100)
    }

    /// A finished command says so in one short line; rows left out of a table are noted under it.
    @Test func aDoneAnswerIsShortAndLeftOutRowsAreNoted() {
        func height(_ view: some View) -> CGFloat {
            NSHostingView(rootView: view.frame(width: 600)).fittingSize.height
        }
        let done = CommandOutputView(
            output: ShownCommandOutput(command: .status, output: .done), actions: OutputActions(model: model(), sessionId: Self.id))
        #expect(done.output.content == .done("Done."))
        #expect(height(done) > 0 && height(done) < 100)
        let rows = [["System prompt", "3.1k"]]
        #expect(height(OutputTable(title: "", rows: rows, hidden: 3)) > height(OutputTable(title: "", rows: rows, hidden: 0)))
    }

    /// Moving the highlight asks the list to scroll to that row (the last row past the end);
    /// the view asks on every move.
    @Test func theListScrollsToTheHighlight() {
        let many = (0..<40).map { CommandPaletteTests.command("cmd\($0)", "Command number \($0)") }
        let index = CommandPalette.index(catalog: CommandPaletteTests.catalog(many), agent: .claude)
        var state = PaletteState(sessionId: Self.id, index: index, returnTo: .none).querying("")
        #expect(CommandPaletteView.scrollTarget(state.rows, selection: 3) == state.rows[3].id)
        #expect(CommandPaletteView.scrollTarget(state.rows, selection: state.rows.count + 5) == state.rows.last?.id)
        func palette() -> CommandPaletteView { CommandPaletteView(state: state, actions: PaletteActions(model: model())) }
        let host = NSHostingView(rootView: palette())
        host.frame = CGRect(x: 0, y: 0, width: 720, height: 520)
        host.layoutSubtreeIfNeeded()
        state.selection = state.rows.count - 1
        host.rootView = palette()
        host.layoutSubtreeIfNeeded()
        #expect(host.rootView.state.selection == state.rows.count - 1)
    }

    /// The session view shows the palette, the sheet and the answer of its own session.
    @Test func theSessionViewShowsTheCommandSurfaces() throws {
        let model = model()
        let session = try #require(model.selectedSession)
        let view = SessionView(model: model, session: session, host: nil)
        let size = CGSize(width: 900, height: 700)
        model.togglePalette()
        #expect(renderPNG(NSHostingController(rootView: view), size: size) != nil)
        model.closePalette()
        model.perform(.needsArgument(.goal), sessionId: Self.id)
        model.apply(.commandOutput(sessionId: Self.id, command: .review, output: .text("Context: 12%")))
        #expect(renderPNG(NSHostingController(rootView: view), size: size) != nil)
    }

    /// A held Return in the composer sends once; the repeats are swallowed.
    @Test func aHeldReturnInTheComposerSendsOnce() {
        var submits = 0
        let editor = ComposerEditor(text: .constant("hi"), isFocused: .constant(false), onSubmit: { submits += 1 }, onCommand: { _ in false })
        let coordinator = ComposerEditorCoordinator(parent: editor)
        coordinator.textView.keyIsRepeat = true
        #expect(coordinator.perform(#selector(NSResponder.insertNewline(_:)), shift: false))
        coordinator.textView.keyIsRepeat = false
        #expect(coordinator.perform(#selector(NSResponder.insertNewline(_:)), shift: false))
        #expect(submits == 1)
        coordinator.textView.keyDown(with: keyEvent("a", repeating: true, code: 0))
        #expect(!coordinator.textView.keyIsRepeat)
    }

    // MARK: Caret

    final class TextBox {
        var text: String
        init(_ text: String) { self.text = text }
    }

    func coordinator(_ box: TextBox) -> ComposerEditorCoordinator {
        let editor = ComposerEditor(
            text: Binding(get: { box.text }, set: { box.text = $0 }), isFocused: .constant(false), onSubmit: {},
            onCommand: { _ in false })
        let coordinator = ComposerEditorCoordinator(parent: editor)
        coordinator.textView.string = box.text
        return coordinator
    }

    /// U1's `show` keeps the caret when the model extends the text; a completion must put
    /// it after what it inserted.
    @Test func anAcceptedCompletionPutsTheCaretAtTheEnd() {
        let box = TextBox("/co")
        let coordinator = coordinator(box)
        coordinator.textView.setSelectedRange(NSRange(location: 3, length: 0))
        coordinator.place("/compact ")
        #expect(coordinator.textView.string == "/compact ")
        #expect(coordinator.textView.selectedRange() == NSRange(location: 9, length: 0))
        // The same text again only moves the caret.
        coordinator.textView.setSelectedRange(NSRange(location: 1, length: 2))
        coordinator.place("/compact ")
        #expect(coordinator.textView.selectedRange() == NSRange(location: 9, length: 0))
        #expect(box.text == "/co")
    }

    /// During an input method's composition the marked text is ended first: nothing marked
    /// is left over the completed word, and the model's text is not overwritten meanwhile.
    @Test func aCompletionDuringACompositionEndsItAndPlacesTheCaret() {
        let box = TextBox("/co")
        let coordinator = coordinator(box)
        coordinator.textView.setSelectedRange(NSRange(location: 3, length: 0))
        coordinator.textView.setMarkedText("m", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(coordinator.textView.hasMarkedText())
        box.text = "/co"
        coordinator.place("/compact ")
        #expect(!coordinator.textView.hasMarkedText())
        #expect(coordinator.textView.string == "/compact ")
        #expect(coordinator.textView.selectedRange() == NSRange(location: 9, length: 0))
        #expect(box.text == "/co")
        // A later edit of the user's is reported again.
        coordinator.textView.insertText("x", replacementRange: coordinator.textView.selectedRange())
        #expect(box.text == "/compact x")
    }
}
