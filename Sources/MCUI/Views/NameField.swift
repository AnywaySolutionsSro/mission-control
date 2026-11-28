import AppKit
import SwiftUI

/// What a `NameField` does with its keys and text.
struct NameFieldActions {
    var onChange: (String) -> Void
    /// Return.
    var onSubmit: () -> Void
    /// Escape.
    var onCancel: () -> Void
    /// Tab (+1) and Shift-Tab (-1); nil leaves them to AppKit's key view loop.
    var onStep: ((Int) -> Void)?
    /// The field took the keyboard (true) or gave it up (false).
    var onFocus: (Bool) -> Void = { _ in }
}

/// A one-line name field (W4-NAME): the open session's name in its header, and New session's
/// Name step. AppKit's text field, because SwiftUI's cannot take Tab and Shift-Tab for the
/// panel's steps; Return and Escape are told apart the same way. It takes the keyboard while
/// `isActive` and gives it back after.
struct NameField: NSViewRepresentable {
    let text: String
    let placeholder: String
    let isActive: Bool
    let actions: NameFieldActions

    func makeCoordinator() -> NameFieldCoordinator {
        NameFieldCoordinator(actions: actions)
    }

    func makeNSView(context: Context) -> NSTextField {
        context.coordinator.field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.actions = actions
        context.coordinator.sync(text: text, placeholder: placeholder, isActive: isActive)
    }
}

@MainActor
final class NameFieldCoordinator: NSObject, NSTextFieldDelegate {
    static let font = NSFont.systemFont(ofSize: 13)

    var actions: NameFieldActions
    let field: NSTextField

    init(actions: NameFieldActions) {
        self.actions = actions
        field = NSTextField(string: "")
        super.init()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = Self.font
        field.usesSingleLineMode = true
        field.lineBreakMode = .byTruncatingTail
        field.cell?.isScrollable = true
        field.delegate = self
    }

    /// Shows the model's text (it may be cleared or prefilled) and moves the keyboard.
    func sync(text: String, placeholder: String, isActive: Bool) {
        if field.stringValue != text {
            field.stringValue = text
        }
        field.placeholderString = placeholder
        wantsFocus = isActive
        syncFocus(isActive: isActive)
        // A field that just appeared is not in its window yet: once more after this update.
        DispatchQueue.main.async { [weak self] in
            self?.syncFocusLater()
        }
    }

    /// Whether the last update asked for the keyboard.
    private(set) var wantsFocus = false

    func syncFocusLater() {
        syncFocus(isActive: wantsFocus)
    }

    var isFocused: Bool {
        field.currentEditor() != nil
    }

    func syncFocus(isActive: Bool) {
        guard let window = field.window else { return }
        if isActive, !isFocused {
            window.makeFirstResponder(field)
            actions.onFocus(true)
        } else if !isActive, isFocused {
            window.makeFirstResponder(nil)
        }
    }

    func controlTextDidChange(_ notification: Notification) {
        actions.onChange(field.stringValue)
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        actions.onFocus(false)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        perform(selector)
    }

    /// Return submits, Escape cancels, Tab and Shift-Tab step when the owner takes them.
    func perform(_ selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            actions.onSubmit()
        case #selector(NSResponder.cancelOperation(_:)):
            actions.onCancel()
        case #selector(NSResponder.insertTab(_:)):
            return step(1)
        case #selector(NSResponder.insertBacktab(_:)):
            return step(-1)
        default:
            return false
        }
        return true
    }

    private func step(_ offset: Int) -> Bool {
        guard let onStep = actions.onStep else { return false }
        onStep(offset)
        return true
    }
}
