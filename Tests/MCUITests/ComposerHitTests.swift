import AppKit
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// The user could neither click nor focus the session composer in the real window. Host the
/// real RootView with a session open and ask AppKit which view a click on the composer hits.
@MainActor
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
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 1280, height: 800), styleMask: [.titled, .resizable],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: RootView(model: model, terminalHost: nil)
            .environment(\.terminalLauncher, .inert)
            .environment(\.terminalSurface, .preview))
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        for _ in 0..<10 { try await Task.sleep(for: .milliseconds(50)) }
        let textView = try #require(find(ComposerTextView.self, in: window.contentView))
        #expect(model.focusComposer())
        for _ in 0..<50 where window.firstResponder !== textView {
            try await Task.sleep(for: .milliseconds(40))
        }
        #expect(window.firstResponder === textView)
        #expect(!model.rootTakesKeyboard)
    }
}
