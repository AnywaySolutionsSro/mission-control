import AppKit
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// The New session panel hosted in a real window: who has the keyboard on open and after
/// each step, and that key events sent through the window reach the steps.
@MainActor
struct NewSessionWindowTests {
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

    func makeWindow() -> NSWindow {
        NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 620, height: 640), styleMask: [.titled], backing: .buffered,
            defer: true)
    }

    func key(
        _ characters: String, code: UInt16, _ flags: NSEvent.ModifierFlags = [], in window: NSWindow
    ) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false,
            keyCode: code))
    }

    func find<View: NSView>(_ type: View.Type, in view: NSView?) -> View? {
        guard let view else { return nil }
        return view as? View ?? view.subviews.lazy.compactMap { find(type, in: $0) }.first
    }

    func settle() async throws {
        try await Task.sleep(for: .milliseconds(50))
    }

    /// Waits up to 5 s for `window`'s first responder to be `view`: in a full parallel run the
    /// main actor is busy, and SwiftUI can apply focus later than the fixed pause.
    func firstResponder(of window: NSWindow, becomes view: NSView) async -> Bool {
        for _ in 0..<500 where window.firstResponder !== view {
            try? await Task.sleep(for: .milliseconds(10))
        }
        return window.firstResponder === view
    }

    /// Waits up to 5 s for a view of `type` to appear in `window` (SwiftUI can add it late).
    func appears<View: NSView>(_ type: View.Type, in window: NSWindow) async -> View? {
        for _ in 0..<500 where find(type, in: window.contentView) == nil {
            try? await Task.sleep(for: .milliseconds(10))
        }
        return find(type, in: window.contentView)
    }

    /// Waits up to 5 s for `field` to be edited (its field editor has the keyboard).
    func editing(_ field: NSTextField) async -> Bool {
        for _ in 0..<500 where field.currentEditor() == nil {
            try? await Task.sleep(for: .milliseconds(10))
        }
        return field.currentEditor() != nil
    }

    static let down = String(KeyEquivalent.downArrow.character)
    static let enter = String(KeyEquivalent.return.character)

    @Test func theProjectStepHasTheKeyboardOnOpenAndThePromptComesLast() async throws {
        let model = makeModel()
        model.beginNewSession()
        let window = makeWindow()
        window.contentView = NSHostingView(rootView: NewSessionSheet(model: model))
        window.contentView?.layoutSubtreeIfNeeded()
        try await settle()

        let keys = try #require(find(NewSessionKeyView.self, in: window.contentView))
        let prompt = try #require(find(PromptTextView.self, in: window.contentView))
        #expect(await firstResponder(of: window, becomes: keys))

        // ↓ moves the highlight; Return goes to permissions, a pick to the optional Name.
        window.sendEvent(try key(Self.down, code: 125, in: window))
        #expect(model.newSessionProjectPath == "/Users/me/code/billing-api")
        window.sendEvent(try key(Self.enter, code: 36, in: window))
        #expect(model.newSessionStep == .permissions)
        try await settle()
        #expect(await firstResponder(of: window, becomes: keys))
        window.sendEvent(try key("4", code: 21, in: window))
        #expect(model.newSessionPermissionMode == .bypass)
        #expect(model.newSessionStep == .name)

        // The keyboard goes with it: typed letters are the name's.
        try await settle()
        let name = try #require(await appears(NSTextField.self, in: window))
        #expect(await editing(name))
        window.sendEvent(try key("x", code: 7, in: window))
        #expect(model.newSessionName == "x")
        #expect(model.isTextInputFocused)

        // Return in the Name step moves on to the prompt (last), and the keyboard with it.
        window.sendEvent(try key(Self.enter, code: 36, in: window))
        #expect(model.newSessionStep == .prompt)
        #expect(model.isComposingSession)
        try await settle()
        #expect(await firstResponder(of: window, becomes: prompt))

        // Shift-Tab in the prompt goes back to the Name, and the keyboard with it.
        window.sendEvent(try key("\u{19}", code: 48, .shift, in: window))
        #expect(model.newSessionStep == .name)
        try await settle()
        let nameAgain = try #require(await appears(NSTextField.self, in: window))
        #expect(await editing(nameAgain))

        // Shift-Tab again goes back to permissions, and the keyboard with it.
        window.sendEvent(try key("\u{19}", code: 48, .shift, in: window))
        #expect(model.newSessionStep == .permissions)
        try await settle()
        #expect(await firstResponder(of: window, becomes: keys))

        // A key the panel does not use goes on up the responder chain.
        window.sendEvent(try key("x", code: 7, .control, in: window))
        #expect(model.newSessionStep == .permissions)
        #expect(!keys.handle(try key("", code: 0, in: window)))

        window.sendEvent(try key(Self.enter, code: 36, .command, in: window))
        #expect(sent.all.last == .startSession(
            projectPath: "/Users/me/code/billing-api", prompt: nil, permissionMode: .bypass, title: "x"))
        #expect(!model.isComposingSession)
    }

    @Test func closingThePanelOverALiveTerminalGivesItTheKeyboardBack() async throws {
        let model = makeModel()
        model.openLiveView(sessionId: Fixtures.sessions[0].id)
        model.handToTerminal()
        model.beginNewSession()
        // The panel's key catcher has the keyboard outside the prompt step.
        model.goToNewSessionStep(.project)
        let window = makeWindow()
        let holder = NSView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        let terminal = FocusingTerminalView(frame: CGRect(x: 0, y: 40, width: 300, height: 200))
        holder.addSubview(terminal)
        window.contentView?.addSubview(holder)
        let keys = NewSessionKeyView(frame: .zero)
        keys.model = model
        window.contentView?.addSubview(keys)
        try await settle()
        #expect(await firstResponder(of: window, becomes: keys))

        model.cancelNewSession()
        keys.removeFromSuperview()
        try await settle()
        #expect(await firstResponder(of: window, becomes: terminal))
        #expect(FocusingTerminalView.first(in: nil) == nil)
        #expect(FocusingTerminalView.first(in: NSView()) == nil)
    }

    @Test func withoutAModelTheKeyViewStaysOutOfTheWay() async throws {
        let window = makeWindow()
        let keys = NewSessionKeyView(frame: .zero)
        window.contentView?.addSubview(keys)
        try await settle()
        #expect(window.firstResponder !== keys)
        #expect(!keys.handle(try key("j", code: 38, in: window)))
        keys.removeFromSuperview()
    }

    @Test func keyEventsBecomeKeyInputs() throws {
        let window = makeWindow()
        let event = try key("\t", code: 48, [.shift, .command, .option, .control, .function, .numericPad], in: window)
        #expect(KeyInput(event: event) == KeyInput(key: "\t", modifiers: [.shift, .command, .option, .control]))
    }
}
