import AppKit

/// ⌘Z for the Undo toast, in every window. It is decided when the key is pressed
/// (`AppModel.shouldHandleUndoKey`), because what has the keyboard (a field, a web view)
/// is not observable state: a shortcut bound in the view would go stale. A ⌘Z it does not
/// take passes on untouched, so a field or the Edit menu undoes typing.
@MainActor
public enum UndoKeyMonitor {
    public typealias AddMonitor = @MainActor (NSEvent.EventTypeMask, @escaping (NSEvent) -> NSEvent?) -> Any?

    /// Watches key presses for `model` through `add` (the app passes AppKit's local event
    /// monitor); the returned token goes to `remove`.
    public static func install(for model: AppModel, add: AddMonitor) -> Any? {
        add(.keyDown) { [weak model] event in
            handle(event, model: model)
        }
    }

    /// Runs the toast's Undo and swallows the key when it is the toast's ⌘Z now; otherwise
    /// returns the key untouched.
    nonisolated static func handle(_ event: NSEvent, model: AppModel?) -> NSEvent? {
        guard let input = input(of: event) else { return event }
        // Local monitors run on the main thread.
        let taken = MainActor.assumeIsolated { take(input, model: model) }
        return taken ? nil : event
    }

    /// The Z key position (`kVK_ANSI_Z`).
    nonisolated static let zKeyCode: UInt16 = 6

    /// The key as the model reads it. A key that types ASCII is read as typed, a letter
    /// lowercased (Caps Lock): so on Dvorak ⌘Z is the key that types "z", and the Z position,
    /// which types ";", is not. Only a key that types no ASCII (a Cyrillic or Greek layout)
    /// counts as "z" by the Z position.
    nonisolated static func input(of event: NSEvent) -> KeyInput? {
        guard let input = KeyInput(event: event) else { return nil }
        if input.key.isASCII {
            return KeyInput(key: Character(input.key.lowercased()), modifiers: input.modifiers)
        }
        return event.keyCode == zKeyCode ? KeyInput(key: "z", modifiers: input.modifiers) : input
    }

    private static func take(_ input: KeyInput, model: AppModel?) -> Bool {
        guard let model, model.shouldHandleUndoKey(input) else { return false }
        model.undoToast()
        return true
    }
}
