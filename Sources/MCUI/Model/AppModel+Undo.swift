import Foundation

/// An action an Undo toast holds back: it runs once the toast goes, unless Undo is pressed.
struct HeldAction {
    let toastId: UUID
    let commit: @MainActor () -> Void
    let undo: @MainActor () -> Void
}

/// Undo for removals: the change shows at once, and is sent only when its toast goes. The
/// model owns the toast's deadline (`undoLifetime`, paused while the pointer is on the
/// toast), so the change is sent whether or not a window shows the toast. Replacing the
/// toast, closing it, closing the window or quitting sends it at once. Undo (the button or
/// ⌘Z) puts it back and sends nothing.
extension AppModel {
    /// How long an Undo toast stays up before its change is sent.
    static let defaultUndoLifetime: Duration = .seconds(8)

    /// Shows `message` with Undo, holding `commit` back until the toast goes.
    func showUndoToast(
        _ message: String, commit: @escaping @MainActor () -> Void, undo: @escaping @MainActor () -> Void
    ) {
        let undoable = Toast(id: UUID(), kind: .info, message: message, canUndo: true)
        // Replacing an earlier Undo toast commits what it held back.
        toast = undoable
        heldAction = HeldAction(toastId: undoable.id, commit: commit, undo: undo)
        startUndoDeadline(undoable.id)
    }

    /// The toast's Undo: puts the change back, sends nothing, and closes the toast.
    public func undoToast() {
        guard let held = heldAction else { return }
        heldAction = nil
        undoDeadline?.cancel()
        held.undo()
        dismissToast()
    }

    /// The pointer is on the Undo toast (the deadline waits) or left it (it starts again).
    public func undoToastHovered(_ hovering: Bool) {
        guard let held = heldAction else { return }
        if hovering {
            undoDeadline?.cancel()
        } else {
            startUndoDeadline(held.toastId)
        }
    }

    /// Sends what an Undo toast holds back, now: the window closes or the app quits.
    public func flushHeldAction() {
        guard heldAction != nil else { return }
        dismissToast()
    }

    /// Runs the held action once its toast is no longer shown.
    func commitHeldActionIfGone() {
        guard let held = heldAction, toast?.id != held.toastId else { return }
        heldAction = nil
        undoDeadline?.cancel()
        held.commit()
    }

    private func startUndoDeadline(_ id: UUID) {
        undoDeadline?.cancel()
        let lifetime = undoLifetime
        undoDeadline = Task { [weak self] in
            guard (try? await Task.sleep(for: lifetime)) != nil else { return }
            self?.expireUndoToast(id)
        }
    }

    /// The deadline of toast `id` passed: it closes, unless a newer toast replaced it.
    func expireUndoToast(_ id: UUID) {
        guard toast?.id == id else { return }
        dismissToast()
    }
}
