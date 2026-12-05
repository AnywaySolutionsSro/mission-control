import AppKit
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// The draft, focus and sends a hosted composer works on.
@MainActor
@Observable
final class ComposerBox {
    var text = ""
    var focused = true
    var sent: [String] = []
}

/// A composer bound to a box; Send records the draft and clears it, as the model will.
struct ComposerHarness: View {
    @Bindable var box: ComposerBox
    var agent: AgentKind = .claude
    var disabledReason: String?

    var body: some View {
        Composer(
            text: $box.text, isFocused: $box.focused, agent: agent, permissionMode: .rules,
            disabledReason: disabledReason
        ) {
            box.sent.append(box.text)
            box.text = ""
        }
        .padding(.top, 260)
        .padding(.horizontal, 20)
    }
}

/// The composer hosted in a real window: keys go through AppKit's key bindings to the
/// editor, and from there to the suggestion list, the draft and Send.
@MainActor
@Suite(.testWindows)
struct ComposerWindowTests {
    /// Regression: a click into the composer took the keyboard, and the next SwiftUI update
    /// (before the click's focus report reached the model) took it straight back.
    @Test func aClickIntoTheComposerKeepsTheKeyboardThroughUpdates() async throws {
        let box = ComposerBox()
        box.focused = false
        let (window, textView) = try await host(ComposerHarness(box: box))
        #expect(window.firstResponder !== textView)
        // The click: AppKit gives the text view the keyboard; then an unrelated update runs
        // while the model still says "not focused".
        window.makeFirstResponder(textView)
        box.text = "x"
        // The update has run once the editor shows "x"; the click's report reaches the model.
        await applied(in: window, box)
        #expect(await eventually { box.focused })
        #expect(window.firstResponder === textView)
    }

    func makeWindow() -> NSWindow {
        TestWindow(
            contentRect: CGRect(x: 0, y: 0, width: 640, height: 420), styleMask: [.titled], backing: .buffered,
            defer: true)
    }

    func host(_ harness: ComposerHarness) async throws -> (NSWindow, ComposerTextView) {
        let window = makeWindow()
        window.contentView = NSHostingView(rootView: harness)
        window.contentView?.layoutSubtreeIfNeeded()
        try #require(await eventually { find(ComposerTextView.self, in: window.contentView) != nil })
        let textView = try #require(find(ComposerTextView.self, in: window.contentView))
        return (window, textView)
    }

    func key(
        _ characters: String, code: UInt16, _ flags: NSEvent.ModifierFlags = [], in window: NSWindow
    ) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false,
            keyCode: code))
    }

    func type(_ text: String, in window: NSWindow, _ box: ComposerBox) async throws {
        for character in text {
            window.sendEvent(try key(String(character), code: 0, in: window))
        }
        await applied(in: window, box)
    }

    func press(
        _ characters: String, code: UInt16, _ flags: NSEvent.ModifierFlags = [], in window: NSWindow, _ box: ComposerBox
    ) async throws {
        window.sendEvent(try key(characters, code: code, flags, in: window))
        await applied(in: window, box)
    }

    /// Waits until what a key did is applied: the window laid out (SwiftUI applies its pending
    /// update there, the model's draft into the editor among it) and the editor shows the
    /// model's draft. A condition, polled by `eventually`, never a time.
    func applied(in window: NSWindow, _ box: ComposerBox) async {
        let textView = find(ComposerTextView.self, in: window.contentView)
        #expect(await eventually {
            window.contentView?.layoutSubtreeIfNeeded()
            return textView?.string == box.text
        }, "the editor never showed the model's draft")
    }

    func find<View: NSView>(_ type: View.Type, in view: NSView?) -> View? {
        guard let view else { return nil }
        return view as? View ?? view.subviews.lazy.compactMap { find(type, in: $0) }.first
    }

    /// Waits until the editor shows the draft the model holds. A change the model makes
    /// (an accepted completion, a send) reaches the text view on SwiftUI's next update, which
    /// a fixed wait does not always cover on a loaded machine; keys typed before it lands
    /// would go into the old text.
    func caughtUp(_ textView: ComposerTextView, with box: ComposerBox) async throws {
        #expect(await eventually { textView.string == box.text }, "the editor never showed the model's draft")
    }

    static let up = String(KeyEquivalent.upArrow.character)
    static let down = String(KeyEquivalent.downArrow.character)
    static let enter = "\r"
    static let escape = "\u{1B}"

    /// An accepted completion leaves the caret after `/name `, ready for an argument (the
    /// editor keeps the caret when text is only appended, so the composer asks for it).
    @Test func anAcceptedCompletionLeavesTheCaretAtTheEnd() async throws {
        let box = ComposerBox()
        let (window, textView) = try await host(ComposerHarness(box: box))
        try await type("/co", in: window, box)
        try await press("\t", code: 48, in: window, box)
        #expect(box.text == "/compact ")
        try await caughtUp(textView, with: box)
        #expect(textView.selectedRange() == NSRange(location: 9, length: 0))
        try await type("now", in: window, box)
        #expect(box.text == "/compact now")
    }

    @Test func slashSuggestionsTakeArrowsReturnTabAndEscape() async throws {
        let box = ComposerBox()
        let (window, textView) = try await host(ComposerHarness(box: box))
        #expect(window.firstResponder === textView)

        // "/c" opens the list; ↓ moves to the second command, Return accepts it.
        try await type("/c", in: window, box)
        #expect(box.text == "/c")
        try await press(Self.down, code: 125, in: window, box)
        try await press(Self.down, code: 125, in: window, box)
        try await press(Self.up, code: 126, in: window, box)
        try await press(Self.enter, code: 36, in: window, box)
        #expect(box.text == "/compact ")
        #expect(box.sent.isEmpty)

        // Tab accepts too.
        try await caughtUp(textView, with: box)
        textView.selectAll(nil)
        try await type("/mo", in: window, box)
        try await press("\t", code: 48, in: window, box)
        #expect(box.text == "/model ")

        // Escape closes the list; Return then sends what is typed.
        try await caughtUp(textView, with: box)
        textView.selectAll(nil)
        try await type("/co", in: window, box)
        try await press(Self.escape, code: 53, in: window, box)
        #expect(window.firstResponder === textView)
        try await press(Self.enter, code: 36, in: window, box)
        #expect(box.sent == ["/co"])
        #expect(box.text.isEmpty)
        try await caughtUp(textView, with: box)
        #expect(textView.string.isEmpty)

        // A fully typed command sends on Return rather than being accepted again.
        try await type("/clear", in: window, box)
        try await press(Self.enter, code: 36, in: window, box)
        #expect(box.sent == ["/co", "/clear"])
    }

    @Test func returnSendsShiftAndOptionReturnBreakLinesEscapeLetsGo() async throws {
        let box = ComposerBox()
        let (window, textView) = try await host(ComposerHarness(box: box, agent: .codex))

        // Return on an empty draft sends nothing.
        try await press(Self.enter, code: 36, in: window, box)
        #expect(box.sent.isEmpty)

        try await type("Fix the build", in: window, box)
        try await press(Self.enter, code: 36, .shift, in: window, box)
        try await type("then test", in: window, box)
        try await press(Self.enter, code: 36, .option, in: window, box)
        try await type("and push", in: window, box)
        #expect(box.text == "Fix the build\nthen test\nand push")
        // ↑ with no list open moves the caret, as in any text view.
        try await press(Self.up, code: 126, in: window, box)
        #expect(box.text == "Fix the build\nthen test\nand push")

        try await press(Self.enter, code: 36, in: window, box)
        #expect(box.sent == ["Fix the build\nthen test\nand push"])
        #expect(box.text.isEmpty)

        // Tab and Shift-Tab leave for the next key view; Escape gives the keyboard back.
        try await press("\t", code: 48, in: window, box)
        try await press("\u{19}", code: 48, .shift, in: window, box)
        window.makeFirstResponder(textView)
        #expect(await eventually { box.focused })
        // Escape changes no draft: the focus it gives back is waited for itself.
        try await press(Self.escape, code: 53, in: window, box)
        #expect(await eventually { !box.focused })
        #expect(await eventually { window.firstResponder !== textView })

        // Focusing again from the model takes the keyboard back. The model's change reaches the
        // editor in SwiftUI's next update, which the window's layout applies (as in `applied`):
        // this window is never on screen, so a loaded run loop alone may not get to it.
        box.focused = true
        #expect(await eventually {
            window.contentView?.layoutSubtreeIfNeeded()
            return window.firstResponder === textView
        })
    }

    @Test func aDisabledComposerTakesNoKeyboardAndSendsNothing() async throws {
        let box = ComposerBox()
        box.text = "/co"
        let (window, textView) = try await host(ComposerHarness(box: box, disabledReason: Composer.disconnected))
        #expect(window.firstResponder !== textView)
        #expect(!textView.isEditable)
    }

    @Test func theEditorGrowsFromOneToTenLines() {
        let textView = ComposerTextView.make(font: ComposerEditor.font, width: 400, height: 20)
        let line = textView.layoutManager!.defaultLineHeight(for: ComposerEditor.font)
        let height = { (text: String) in
            textView.string = text
            return ComposerTextView.fittingHeight(of: textView, width: 400, lines: ComposerEditor.lines)
        }
        #expect(height("") == line.rounded(.up))
        #expect(height("one") == line.rounded(.up))
        #expect(abs(height("1\n2\n3") - 3 * line) < 1)
        #expect(abs(height(Array(repeating: "x", count: 20).joined(separator: "\n")) - 10 * line) < 1)
        #expect(ComposerTextView.fittingHeight(of: textView, width: 0, lines: 1...8) >= line)
    }
}

/// The composer's actions, called directly.
@MainActor
@Suite(.testWindows)
struct ComposerActionTests {
    func composer(_ box: ComposerBox, canSend: Bool = true, isSending: Bool = false, disabledReason: String? = nil) -> Composer {
        Composer(
            text: Binding(get: { box.text }, set: { box.text = $0 }),
            isFocused: Binding(get: { box.focused }, set: { box.focused = $0 }),
            agent: .claude, permissionMode: .rules, canSend: canSend, isSending: isSending,
            disabledReason: disabledReason
        ) {
            box.sent.append(box.text)
        }
    }

    @Test func sendNeedsADraftAndASessionThatTakesIt() {
        let box = ComposerBox()
        box.text = "  \n "
        composer(box).send()
        #expect(box.sent.isEmpty)
        box.text = "hi"
        composer(box, canSend: false).send()
        composer(box, isSending: true).send()
        composer(box, disabledReason: Composer.ended).send()
        #expect(box.sent.isEmpty)
        #expect(!composer(box, disabledReason: Composer.ended).isEnabled)
        composer(box).send()
        #expect(box.sent == ["hi"])
    }

    /// Tab and → reach the list through `acceptHighlighted` (the key router routes them).
    @Test func acceptHighlightedFillsTheEditorOnlyWhileTheListIsOpen() {
        let box = ComposerBox()
        box.text = "/co"
        #expect(composer(box).acceptHighlighted())
        #expect(box.text == "/compact ")
        box.text = "plain"
        #expect(!composer(box).acceptHighlighted())
        #expect(box.text == "plain")
    }

    @Test func aDisabledComposerListsNoCommands() {
        let box = ComposerBox()
        box.text = "/co"
        #expect(!composer(box).visibleSuggestions.isEmpty)
        #expect(composer(box, disabledReason: Composer.disconnected).visibleSuggestions.isEmpty)
        #expect(!composer(box, disabledReason: Composer.disconnected).handleKey(.down))
    }

    @Test func clickingASuggestionPutsItInTheEditor() {
        let box = ComposerBox()
        box.text = "/co"
        box.focused = false
        let command = CommandPalette.fallbackRows(.claude).first { $0.title == "/compact" }!
        SlashSuggestionRow(command: command, isHighlighted: false, onAccept: composer(box).accept).pick()
        #expect(box.text == "/compact ")
        #expect(box.focused)
    }

    @Test func chipsLabelContextAndToneTheRiskyMode() {
        #expect(ComposerChips.contextLabel(0.344) == "34% context")
        #expect(ComposerChips.contextLabel(1.7) == "100% context")
        #expect(ComposerChips.contextLabel(-1) == "0% context")
        #expect(ComposerChips.tone(for: .bypass) == .danger)
        #expect(ComposerChips.tone(for: .acceptEdits) == .neutral)
    }

    /// The text view outlives its coordinator (the view goes while it resigns the keyboard).
    @Test func aFocusChangeAfterTheCoordinatorIsGoneIsIgnored() {
        let box = ComposerBox()
        let editor = ComposerEditor(
            text: Binding(get: { box.text }, set: { box.text = $0 }),
            isFocused: Binding(get: { box.focused }, set: { box.focused = $0 }),
            onSubmit: {}, onCommand: { _ in false })
        weak var gone: ComposerEditorCoordinator?
        let textView = autoreleasepool {
            let coordinator = ComposerEditorCoordinator(parent: editor)
            gone = coordinator
            return coordinator.textView
        }
        #expect(gone == nil)
        textView.onFocusChange?(false)
        #expect(box.focused == ComposerBox().focused)
    }

    /// A new caret request whose caret names the shown text puts the caret at its offset.
    @Test func aCaretRequestForTheShownTextPlacesTheCaretThere() throws {
        let box = ComposerBox()
        box.text = "see @planner now"
        func editor(_ request: Int, caret: ComposerCaret?) -> ComposerEditor {
            ComposerEditor(
                text: Binding(get: { box.text }, set: { box.text = $0 }),
                isFocused: Binding(get: { box.focused }, set: { box.focused = $0 }),
                caretRequest: request, caret: caret, onSubmit: {}, onCommand: { _ in false })
        }
        let host = NSHostingView(rootView: editor(0, caret: nil))
        host.frame = CGRect(x: 0, y: 0, width: 400, height: 120)
        host.layoutSubtreeIfNeeded()
        func textView(in view: NSView) -> ComposerTextView? {
            view as? ComposerTextView ?? view.subviews.lazy.compactMap(textView(in:)).first
        }
        let textView = try #require(textView(in: host))
        host.rootView = editor(1, caret: ComposerCaret(text: "see @planner now", offset: 4))
        host.layoutSubtreeIfNeeded()
        #expect(textView.string == "see @planner now")
        #expect(textView.selectedRange() == NSRange(location: 4, length: 0))
    }

    @Test func theEditorCoordinatorIsSafeOutsideAWindow() {
        let box = ComposerBox()
        let editor = ComposerEditor(
            text: Binding(get: { box.text }, set: { box.text = $0 }),
            isFocused: Binding(get: { box.focused }, set: { box.focused = $0 }),
            onSubmit: {}, onCommand: { _ in false })
        let coordinator = ComposerEditorCoordinator(parent: editor)
        #expect(coordinator.handle(.next))
        #expect(coordinator.handle(.previous))
        #expect(!coordinator.handle(.down))
        // A newline is the text view's own: it goes into the text.
        #expect(!coordinator.handle(.newline))
        #expect(coordinator.handle(.cancel))
        #expect(!box.focused)
        #expect(!coordinator.perform(#selector(NSResponder.moveLeft(_:))))
        #expect(coordinator.textView.accessibilityLabel() == "Message")
    }

    /// Live bug: the text view kept an autoresizing margin from its first size and wrapped
    /// ~200 pt early, while the height was measured at the full width.
    @Test func theTextViewWrapsAtTheWidthItIsMeasuredAt() {
        let editor = ComposerEditor(text: .constant(""), isFocused: .constant(false), isEnabled: true, onSubmit: {}, onCommand: { _ in false })
        let coordinator = editor.makeCoordinator()
        let scroll = ComposerTextView.scrollView(around: coordinator.textView)
        scroll.scrollerStyle = .overlay
        scroll.frame = CGRect(x: 0, y: 0, width: 840, height: 20)
        // A stale, narrower text view (the old autoresizing margin) is made as wide as measured.
        coordinator.textView.setFrameSize(CGSize(width: 640, height: 20))
        let line = coordinator.textView.layoutManager!.defaultLineHeight(for: ComposerEditor.font)
        coordinator.textView.string = String(repeating: "x", count: 120)
        let width = ComposerTextView.textWidth(in: 840, scrollerStyle: .overlay)
        let before = coordinator.textView.frame
        let height = ComposerTextView.fit(coordinator.textView, width: width, lines: ComposerEditor.lines)
        #expect(height > line * 1.5)
        // Measuring leaves the view alone (FEEL2); laid out, the scroll view gives it its width.
        #expect(coordinator.textView.frame == before)
        scroll.tile()
        coordinator.textView.layoutManager!.ensureLayout(for: coordinator.textView.textContainer!)
        let used = coordinator.textView.layoutManager!.usedRect(for: coordinator.textView.textContainer!).height
        #expect(coordinator.textView.frame.width == 840)
        #expect(abs(used - height) < 1, "wraps to \(used), measured \(height), line \(line)")
        // When the editor ends up narrower than proposed, the text view follows its real width.
        scroll.frame.size.width = 700
        scroll.tile()
        #expect(coordinator.textView.frame.width == scroll.contentSize.width)
        scroll.tile()
        #expect(coordinator.textView.frame.width == 700)
        #expect(ComposerTextView.textWidth(in: 840, scrollerStyle: .legacy) < 840)
        #expect(ComposerTextView.textWidth(in: 0, scrollerStyle: .legacy) == 1)
    }
}
