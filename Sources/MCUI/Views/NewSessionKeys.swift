import AppKit
import SwiftUI

/// Takes the keyboard for the New session panel's project and permission steps.
///
/// An AppKit view rather than SwiftUI focus: the window's SwiftUI focus is not reliably on
/// the root when the panel opens (over a live terminal, or after a click), and AppKit's key
/// view loop would then walk the panel's controls in its own order. This view becomes the
/// first responder whenever a step other than the prompt is current (the prompt's editor
/// takes it in that step, and the Name field in its own) and sends every key to `AppModel.handle`.
struct NewSessionKeyCatcher: NSViewRepresentable {
    let model: AppModel
    let step: NewSessionStep

    func makeNSView(context: Context) -> NewSessionKeyView {
        let view = NewSessionKeyView(frame: .zero)
        view.model = model
        return view
    }

    func updateNSView(_ view: NewSessionKeyView, context: Context) {
        view.model = model
        view.takeKeyboardIfActive()
    }
}

final class NewSessionKeyView: NSView {
    weak var model: AppModel?

    override var acceptsFirstResponder: Bool { true }

    var isActive: Bool {
        model.map { $0.isComposingSession && ![.prompt, .name].contains($0.newSessionStep) } == true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        takeKeyboardIfActive()
    }

    /// Now, and again after the current event: SwiftUI moves its own focus while handling
    /// a click, which could otherwise take the keyboard straight back.
    func takeKeyboardIfActive() {
        focusNow()
        DispatchQueue.main.async { [weak self] in
            self?.focusNow()
        }
    }

    private func focusNow() {
        guard isActive, let window, window.firstResponder !== self else { return }
        window.makeFirstResponder(self)
    }

    /// Closing the panel over a live terminal gives the terminal the keyboard back.
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil, let window, model?.showsLiveTerminal == true {
            FocusingTerminalView.first(in: window.contentView)?.takeKeyboard()
        }
    }

    override func keyDown(with event: NSEvent) {
        if !handle(event) {
            super.keyDown(with: event)
        }
    }

    func handle(_ event: NSEvent) -> Bool {
        guard let input = KeyInput(event: event) else { return false }
        return model?.handle(input) == true
    }
}

extension KeyInput {
    private static let modifierMap: [(NSEvent.ModifierFlags, EventModifiers)] = [
        (.shift, .shift), (.command, .command), (.option, .option), (.control, .control),
    ]

    /// An AppKit key event's key and modifiers (arrows' function-key flags dropped).
    init?(event: NSEvent) {
        guard let key = event.charactersIgnoringModifiers?.first else { return nil }
        let flags = event.modifierFlags
        let modifiers = Self.modifierMap.filter { flags.contains($0.0) }.map(\.1)
        self.init(key: key, modifiers: EventModifiers(modifiers))
    }
}

extension FocusingTerminalView {
    /// The first live terminal under `view`, if any.
    static func first(in view: NSView?) -> FocusingTerminalView? {
        guard let view else { return nil }
        if let terminal = view as? FocusingTerminalView {
            return terminal
        }
        return view.subviews.lazy.compactMap { first(in: $0) }.first
    }
}
