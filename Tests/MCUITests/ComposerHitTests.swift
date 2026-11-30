import AppKit
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// The user could neither click nor focus the session composer in the real window. Host the
/// real RootView with a session open and ask AppKit which view a click on the composer hits.
@MainActor
@Suite(.testWindows)
struct ComposerHitTests {
    func find<View: NSView>(_ type: View.Type, in view: NSView?) -> View? {
        guard let view else { return nil }
        return view as? View ?? view.subviews.lazy.compactMap { find(type, in: $0) }.first
    }

    /// A click on the card focuses the editor; a disabled composer ignores it.
    @Test func aClickOnTheCardFocusesTheEditor() {
        var focused = false
        let binding = Binding(get: { focused }, set: { focused = $0 })
        Composer(text: .constant(""), isFocused: binding, agent: .claude, permissionMode: .rules, onSend: {}).focusEditor()
        #expect(focused)
        focused = false
        Composer(
            text: .constant(""), isFocused: binding, agent: .claude, permissionMode: .rules,
            disabledReason: Composer.disconnected, onSend: {}
        ).focusEditor()
        #expect(!focused)
    }

    /// The real window: a session open, the model asks for the composer (as a click on the card
    /// or ⌘L does), and the composer's text view ends up with the keyboard.
    @Test func focusingTheComposerInTheRealWindowGivesItTheKeyboard() async throws {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        model.show(.sessions)
        model.select(session: "s-9b10")
        model.apply(.timeline(sessionId: "s-9b10", items: TimelineFixtures.withPlan, reset: true))
        let window = TestWindow(
            contentRect: CGRect(x: 0, y: 0, width: 1280, height: 800), styleMask: [.titled, .resizable],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: RootView(model: model, terminalHost: nil)
            .environment(\.terminalLauncher, .inert)
            .environment(\.terminalSurface, .preview))
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        try #require(await eventually { find(ComposerTextView.self, in: window.contentView) != nil })
        let textView = try #require(find(ComposerTextView.self, in: window.contentView))
        #expect(model.focusComposer())
        #expect(await eventually { window.firstResponder === textView })
        #expect(!model.rootTakesKeyboard)
    }

    /// Typing new lines in the real window grows the editor, one line each, up to ten lines;
    /// past that the editor keeps its height and scrolls.
    @Test func theEditorGrowsWithTypedLinesUpToTenInTheRealWindow() async throws {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        model.show(.sessions)
        model.select(session: "s-9b10")
        model.apply(.timeline(sessionId: "s-9b10", items: TimelineFixtures.withPlan, reset: true))
        let window = TestWindow(
            contentRect: CGRect(x: 0, y: 0, width: 1280, height: 800), styleMask: [.titled, .resizable],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: RootView(model: model, terminalHost: nil)
            .environment(\.terminalLauncher, .inert)
            .environment(\.terminalSurface, .preview))
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        try #require(await eventually { find(ComposerTextView.self, in: window.contentView) != nil })
        let textView = try #require(find(ComposerTextView.self, in: window.contentView))
        let scroll = try #require(textView.enclosingScrollView)
        let line = textView.layoutManager!.defaultLineHeight(for: ComposerEditor.font)
        let empty = scroll.frame.height
        /// The editor's height once it shows `lines` typed lines. The text is cleared first and
        /// the editor waited for back at one line; then, for more than one line, the wait is for
        /// the update the typing makes (the height leaves one line), and the height is read once
        /// after it. The value is asserted by the caller, so an overshoot past the cap is seen.
        func height(afterTyping lines: Int) async throws -> CGFloat {
            textView.insertText("", replacementRange: NSRange(location: 0, length: (textView.string as NSString).length))
            #expect(await eventually { abs(scroll.frame.height - empty) < 2 }, "cleared: \(scroll.frame.height)")
            textView.insertText(Array(repeating: "x", count: lines).joined(separator: "\n"), replacementRange: textView.selectedRange())
            if lines > 1 {
                #expect(await eventually { scroll.frame.height > empty + 2 }, "\(lines) lines never grew the editor")
            }
            return scroll.frame.height
        }
        let one = try await height(afterTyping: 1)
        let four = try await height(afterTyping: 4)
        let ten = try await height(afterTyping: 10)
        let twenty = try await height(afterTyping: 20)
        #expect(abs(four - one - 3 * line) < 2, "one: \(one), four: \(four)")
        #expect(abs(ten - one - 9 * line) < 2, "ten: \(ten)")
        #expect(abs(twenty - ten) < 1, "twenty: \(twenty)")
        // One long line with no breaks wraps onto several lines and grows the editor too.
        _ = try await height(afterTyping: 1)
        textView.insertText(String(repeating: "word ", count: 400), replacementRange: textView.selectedRange())
        #expect(await eventually { scroll.frame.height > one + 2 * line }, "wrapped: \(scroll.frame.height)")
        #expect(textView.frame.width <= scroll.frame.width + 1, "text \(textView.frame.width) scroll \(scroll.frame.width)")
    }

    /// Character by character: the moment the text wraps onto a new line, the editor is tall
    /// enough to show it (the user typed "blind" for half a line before it grew).
    @Test func theEditorGrowsTheMomentALineWraps() async throws {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        model.show(.sessions)
        model.select(session: "s-9b10")
        model.apply(.timeline(sessionId: "s-9b10", items: TimelineFixtures.withPlan, reset: true))
        let window = TestWindow(
            contentRect: CGRect(x: 0, y: 0, width: 1280, height: 800), styleMask: [.titled, .resizable],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: RootView(model: model, terminalHost: nil)
            .environment(\.terminalLauncher, .inert)
            .environment(\.terminalSurface, .preview))
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        try #require(await eventually { find(ComposerTextView.self, in: window.contentView) != nil })
        let textView = try #require(find(ComposerTextView.self, in: window.contentView))
        let scroll = try #require(textView.enclosingScrollView)
        let layout = textView.layoutManager!
        let line = layout.defaultLineHeight(for: ComposerEditor.font)
        var typed = 0
        func needed() -> CGFloat {
            layout.ensureLayout(for: textView.textContainer!)
            return layout.usedRect(for: textView.textContainer!).height
        }
        for character in String(repeating: "word ", count: 60) {
            textView.insertText(String(character), replacementRange: textView.selectedRange())
            typed += 1
            // The update this keystroke makes, waited for by polls: a text that never fits
            // without a further keystroke fails.
            let fits = await eventually { needed() <= scroll.contentSize.height + 1 }
            let shown = scroll.contentSize.height
            if !fits {
                let needed = needed()
                Issue.record("after \(typed) characters the text needs \(needed) but the editor shows \(shown) (line \(line), text width \(textView.frame.width), scroll \(scroll.frame.width))")
                return
            }
        }
    }
}
