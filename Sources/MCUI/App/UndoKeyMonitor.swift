import AppKit

/// ⌘Z for the Undo toast, in every window. It is decided when the key is pressed
/// (`AppModel.shouldHandleUndoKey`), because what has the keyboard (a field, a web view)
/// is not observable state: a shortcut bound in the view would go stale. A ⌘Z it does not
/// take passes on untouched, so a field or the Edit menu undoes typing.
@MainActor
enum UndoKeyMonitor {
    typealias AddMonitor = @MainActor (NSEvent.EventTypeMask, @escaping (NSEvent) -> NSEvent?) -> Any?

    /// Watches key presses for `model`; the returned token goes to `remove`.
    static func install(
        for model: AppModel,
        add: AddMonitor = { NSEvent.addLocalMonitorForEvents(matching: $0, handler: $1) }
    ) -> Any? {
        add(.keyDown) { [weak model] event in
            handle(event, model: model)
        }
    }

    static func remove(_ token: Any?, remove: (Any) -> Void = NSEvent.removeMonitor) {
        if let token { remove(token) }
    }

    /// Runs the toast's Undo and swallows the key when it is the toast's ⌘Z now; otherwise
    /// returns the key untouched.
    nonisolated static func handle(_ event: NSEvent, model: AppModel?) -> NSEvent? {
        guard let input = KeyInput(event: event) else { return event }
        // Local monitors run on the main thread.
        let taken = MainActor.assumeIsolated { take(input, model: model) }
        return taken ? nil : event
    }

    private static func take(_ input: KeyInput, model: AppModel?) -> Bool {
        guard let model, model.shouldHandleUndoKey(input) else { return false }
        model.undoToast()
        return true
    }
}
