import AppKit
import SwiftUI

/// What the palette's and the argument sheet's keys do.
struct PaletteFieldActions {
    var onChange: (String) -> Void
    /// Return (once: a held Return does not repeat it).
    var onSubmit: () -> Void
    /// Escape.
    var onCancel: () -> Void
    /// ↑ (-1) and ↓ (+1); nil leaves them to the field.
    var onMove: ((Int) -> Void)?
    /// ← (-1) and → (+1) while the field is empty; nil leaves them to the field.
    var onSide: ((Int) -> Void)?
    /// ⌘1…⌘9.
    var onDigit: ((Int) -> Void)?
    /// The field gave up the keyboard (a click elsewhere).
    var onEnd: (() -> Void)?
    /// ⌥↩ (`ShortcutCatalog`'s "palette-ask"), which AppKit delivers as a newline that ignores
    /// the field editor; nil leaves it to the field.
    var onAsk: (() -> Void)?
}

/// The keys of the palette's field, the sheet's field and the sheet's key catcher, in one
/// place. Tab and Shift-Tab are always taken, so the keyboard never leaves the transient.
enum PaletteKeys {
    @MainActor
    static func perform(_ selector: Selector, actions: PaletteFieldActions, isEmpty: Bool, isRepeat: Bool) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            if !isRepeat { actions.onSubmit() }
        case #selector(NSResponder.cancelOperation(_:)):
            if !isRepeat { actions.onCancel() }
        case #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
            guard let ask = actions.onAsk else { return false }
            if !isRepeat { ask() }
        case #selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertBacktab(_:)): break
        case #selector(NSResponder.moveUp(_:)): return call(actions.onMove, -1)
        case #selector(NSResponder.moveDown(_:)): return call(actions.onMove, 1)
        case #selector(NSResponder.moveLeft(_:)) where isEmpty: return call(actions.onSide, -1)
        case #selector(NSResponder.moveRight(_:)) where isEmpty: return call(actions.onSide, 1)
        default: return false
        }
        return true
    }

    @MainActor
    private static func call(_ action: ((Int) -> Void)?, _ value: Int) -> Bool {
        guard let action else { return false }
        action(value)
        return true
    }

    /// The digit of a ⌘1…⌘9 key; nil for any other key or modifier.
    static func digit(of event: NSEvent) -> Int? {
        guard event.type == .keyDown, event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
              let character = event.charactersIgnoringModifiers?.first, let digit = character.wholeNumberValue,
              (1...9).contains(digit) else { return nil }
        return digit
    }

    /// The key being handled is held down (only a key event can say).
    static func isRepeat(_ event: NSEvent?) -> Bool {
        guard let event, event.type == .keyDown else { return false }
        return event.isARepeat
    }
}

/// The palette's and the argument sheet's one-line field. It takes the keyboard as soon as it
/// is in a window, so keys typed while the palette appears land in it.
struct PaletteField: NSViewRepresentable {
    let text: String
    let placeholder: String
    let actions: PaletteFieldActions

    func makeCoordinator() -> PaletteFieldCoordinator {
        PaletteFieldCoordinator(actions: actions)
    }

    func makeNSView(context: Context) -> NSTextField {
        context.coordinator.field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.actions = actions
        context.coordinator.sync(text: text, placeholder: placeholder)
    }
}

@MainActor
final class PaletteFieldCoordinator: NSObject, NSTextFieldDelegate {
    var actions: PaletteFieldActions
    let field = KeyboardTakingField(string: "")
    /// Whether the key being handled is held down (tests answer for AppKit).
    var isRepeat: () -> Bool = { PaletteKeys.isRepeat(NSApp?.currentEvent) }

    init(actions: PaletteFieldActions) {
        self.actions = actions
        super.init()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = NSFont.systemFont(ofSize: 15)
        field.usesSingleLineMode = true
        field.lineBreakMode = .byTruncatingTail
        field.cell?.isScrollable = true
        field.delegate = self
        field.onDigit = actions.onDigit
    }

    func sync(text: String, placeholder: String) {
        if field.stringValue != text {
            field.stringValue = text
        }
        field.placeholderString = placeholder
        field.onDigit = actions.onDigit
    }

    func controlTextDidChange(_ notification: Notification) {
        actions.onChange(field.stringValue)
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        actions.onEnd?()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        perform(selector)
    }

    func perform(_ selector: Selector) -> Bool {
        PaletteKeys.perform(selector, actions: actions, isEmpty: field.stringValue.isEmpty, isRepeat: isRepeat())
    }
}

/// A text field that takes the keyboard when it enters a window, and ⌘1…⌘9 when asked.
final class KeyboardTakingField: NSTextField {
    var onDigit: ((Int) -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard let onDigit, let digit = PaletteKeys.digit(of: event) else { return super.performKeyEquivalent(with: event) }
        onDigit(digit)
        return true
    }
}

/// Holds the keyboard where a transient has no field (the review sheet on "Uncommitted"):
/// Return, Escape, arrows and ⌘digits do what the field's would; typing does nothing.
struct KeyCatcher: NSViewRepresentable {
    let actions: PaletteFieldActions

    func makeNSView(context: Context) -> KeyCatcherView {
        let view = KeyCatcherView()
        view.actions = actions
        return view
    }

    func updateNSView(_ view: KeyCatcherView, context: Context) {
        view.actions = actions
    }
}

final class KeyCatcherView: NSView {
    var actions: PaletteFieldActions?
    private var isRepeating = false

    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
    }

    override func keyDown(with event: NSEvent) {
        isRepeating = event.isARepeat
        interpretKeyEvents([event])
        isRepeating = false
    }

    override func doCommand(by selector: Selector) {
        guard let actions, PaletteKeys.perform(selector, actions: actions, isEmpty: true, isRepeat: isRepeating) else {
            super.doCommand(by: selector)
            return
        }
    }

    override func insertText(_ insertString: Any) {}

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard let onDigit = actions?.onDigit, let digit = PaletteKeys.digit(of: event) else {
            return super.performKeyEquivalent(with: event)
        }
        onDigit(digit)
        return true
    }
}
