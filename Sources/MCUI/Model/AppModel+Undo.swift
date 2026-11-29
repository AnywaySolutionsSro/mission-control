import Foundation

/// An action an Undo toast holds back: it runs once the toast goes, unless Undo is pressed.
struct HeldAction {
    let toastId: UUID
    let commit: @MainActor () -> Void
    let undo: @MainActor () -> Void
}

/// Undo for removals: the change shows at once, and is sent only when its toast goes (it
/// timed out, was closed, or another toast replaced it). Undo puts it back and sends nothing.
extension AppModel {
    /// Shows `message` with Undo, holding `commit` back until the toast goes.
    func showUndoToast(
        _ message: String, commit: @escaping @MainActor () -> Void, undo: @escaping @MainActor () -> Void
    ) {
        let undoable = Toast(id: UUID(), kind: .info, message: message, canUndo: true)
        // Replacing an earlier Undo toast commits what it held back.
        toast = undoable
        heldAction = HeldAction(toastId: undoable.id, commit: commit, undo: undo)
    }

    /// The toast's Undo: puts the change back, sends nothing, and closes the toast.
    public func undoToast() {
        guard let held = heldAction else { return }
        heldAction = nil
        held.undo()
        dismissToast()
    }

    /// Runs the held action once its toast is no longer shown.
    func commitHeldActionIfGone() {
        guard let held = heldAction, toast?.id != held.toastId else { return }
        heldAction = nil
        held.commit()
    }
}
