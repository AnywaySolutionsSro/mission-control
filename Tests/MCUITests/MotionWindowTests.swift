import AppKit
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// Motion never costs input (spec §8a.5), in a real window: the palette's field has the
/// keyboard as it is inserted, before its spring has drawn a frame, and keys typed then are
/// kept; a session fading out after a switch never takes the keyboard.
@MainActor
struct MotionWindowTests {
    @MainActor @Observable final class Shown {
        var palette = false
        var queries: [String] = []
    }

    struct PaletteStage: View {
        let shown: Shown
        let actions: PaletteActions

        var body: some View {
            ZStack(alignment: .top) {
                Color.clear
                if shown.palette {
                    CommandPaletteView(state: MotionWindowTests.state, actions: actions)
                        .transition(CommandMotion.transition(reduceMotion: false))
                }
            }
            .animation(CommandMotion.animation(reduceMotion: false), value: shown.palette)
        }
    }

    static var state: PaletteState {
        let index = CommandPalette.index(catalog: CommandPaletteTests.claude, agent: .claude)
        return PaletteState(sessionId: CommandPaletteTests.id, index: index, returnTo: .none)
    }

    func window(_ content: some View) -> NSWindow {
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 720, height: 520), styleMask: [.titled], backing: .buffered,
            defer: true)
        window.contentView = NSHostingView(rootView: content)
        window.contentView?.layoutSubtreeIfNeeded()
        return window
    }

    func editedField(in window: NSWindow) -> NSTextField? {
        (window.firstResponder as? NSTextView)?.delegate as? NSTextField
    }

    @Test func thePaletteFieldHasTheKeyboardFromItsFirstFrame() throws {
        let shown = Shown()
        var actions = PaletteActions(model: AppModel(now: Fixtures.now, clock: { Fixtures.now }))
        actions.setQuery = { shown.queries.append($0) }
        let window = window(PaletteStage(shown: shown, actions: actions))
        #expect(editedField(in: window) == nil)
        shown.palette = true
        // One layout pass, no waiting: the spring has not run, the field already edits.
        window.contentView?.layoutSubtreeIfNeeded()
        let field = try #require(editedField(in: window))
        #expect(field is KeyboardTakingField)
        for character in "co" {
            let event = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: String(character), charactersIgnoringModifiers: String(character),
                isARepeat: false, keyCode: 0))
            window.sendEvent(event)
        }
        #expect(shown.queries.last == "co")
    }

    @Test func aSessionFadingOutNeverTakesTheKeyboard() async throws {
        let leaving = ComposerBox()
        let window = window(ComposerHarness(box: leaving).environment(\.sessionIsLeaving, true))
        try await Task.sleep(for: .milliseconds(50))
        let textView = try #require(ComposerWindowTests().find(ComposerTextView.self, in: window.contentView))
        #expect(leaving.focused)
        #expect(window.firstResponder !== textView)
        // The same composer, not leaving, takes it.
        let staying = ComposerBox()
        let other = self.window(ComposerHarness(box: staying))
        try await Task.sleep(for: .milliseconds(50))
        let otherView = try #require(ComposerWindowTests().find(ComposerTextView.self, in: other.contentView))
        #expect(other.firstResponder === otherView)
    }

    /// As it finishes fading out, a leaving session is drawn as nothing (the reference is the
    /// empty canvas), beside one that stays.
    @Test func aLeavingSessionEndsInvisible() {
        let pair = Canvas {
            HStack {
                Text(verbatim: "Leaving").modifier(SessionLeaving(isLeaving: true))
                Text(verbatim: "Staying").modifier(SessionLeaving(isLeaving: false))
            }
        }
        assertAppearances(of: pair, size: CGSize(width: 240, height: 60), named: "session-leaving")
    }
}
