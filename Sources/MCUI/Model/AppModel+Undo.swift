import AppKit
import Foundation
import MCProtocol
import WebKit

/// An action an Undo toast holds back: it runs once the toast goes, unless Undo is pressed.
struct HeldAction {
    let toastId: UUID
    let commit: @MainActor () -> Void
    let undo: @MainActor () -> Void
    /// When the toast appeared: hovering never keeps it past `undoMaxLife` from here.
    let shownAt: ContinuousClock.Instant
}

/// Undo for removals: the change shows at once, and is sent only when its toast goes. The
/// model owns the toast's deadline: `undoLifetime` (8 s), restarted when the pointer leaves
/// the toast and paused while it is on it, but never more than `undoMaxLife` (30 s) in all,
/// which keeps a laptop's Touch ID proof well inside its two minutes. So the change is sent
/// whether or not a window shows the toast. Closing it, another toast, closing the window
/// and quitting send it at once. Undo (the button, or ⌘Z outside text fields) puts it back
/// and sends nothing.
extension AppModel {
    /// How long an Undo toast stays up before its change is sent.
    static let defaultUndoLifetime: Duration = .seconds(8)
    /// The longest an Undo toast stays up, hovered or not.
    static let defaultUndoMaxLife: Duration = .seconds(30)

    /// Shows `message` with Undo, holding `commit` back until the toast goes.
    func showUndoToast(
        _ message: String, commit: @escaping @MainActor () -> Void, undo: @escaping @MainActor () -> Void
    ) {
        let undoable = Toast(id: UUID(), kind: .info, message: message, canUndo: true)
        // Replacing an earlier Undo toast commits what it held back.
        toast = undoable
        let held = HeldAction(toastId: undoable.id, commit: commit, undo: undo, shownAt: .now)
        heldAction = held
        armUndoDeadline(held, after: undoLifetime)
    }

    /// Whether ⌘Z is the toast's Undo now: never while a text field or the New session
    /// panel has the keyboard, where ⌘Z is the field's own undo. Any field counts, tracked
    /// or not: the key window's first responder being text (`textFieldHasKeyboard`) is enough.
    public var undoKeyIsActive: Bool {
        toast?.canUndo == true && !isTextInputFocused && !isComposingSession && !textFieldHasKeyboard()
    }

    /// The key window's first responder takes text (see `responderTakesText`).
    static func keyWindowEditsText() -> Bool {
        responderTakesText(NSApplication.shared.keyWindow?.firstResponder)
    }

    /// A field's editor or a text view, a text input client composing marked text (an input
    /// method in the live terminal), or anything inside a web view (the Artifacts HTML
    /// preview), where ⌘Z belongs to the page.
    static func responderTakesText(_ responder: NSResponder?) -> Bool {
        if responder is NSText { return true }
        // An input method composing (marked text), e.g. in the live terminal.
        if let client = responder as? NSTextInputClient, client.hasMarkedText() { return true }
        var view = responder as? NSView
        while let current = view {
            if current is WKWebView { return true }
            view = current.superview
        }
        return false
    }

    /// ⌘Z alone (no Shift, Option or Control).
    static func isUndo(_ input: KeyInput) -> Bool {
        input.modifiers == .command && input.key == "z"
    }

    /// Whether a key pressed now is the Undo toast's ⌘Z, judged at that moment: the toast
    /// offers Undo and no text field, web view or the New session panel has the keyboard.
    func shouldHandleUndoKey(_ input: KeyInput) -> Bool {
        Self.isUndo(input) && undoKeyIsActive
    }

    /// The toast's Undo: puts the change back, sends nothing, and closes the toast.
    public func undoToast() {
        guard let held = heldAction else { return }
        heldAction = nil
        undoDeadline?.cancel()
        held.undo()
        dismissToast()
    }

    /// The pointer is on the Undo toast (it waits, up to `undoMaxLife`) or left it (a full
    /// `undoLifetime` again, within the same limit).
    public func undoToastHovered(_ hovering: Bool) {
        guard let held = heldAction else { return }
        armUndoDeadline(held, after: hovering ? undoMaxLife : undoLifetime)
    }

    /// Sends what an Undo toast holds back, now: the app quits (any toast), or the window
    /// showing toast `toastId` closes (that toast only).
    public func flushHeldAction(toastId: UUID? = nil) {
        guard let held = heldAction, toastId == nil || toastId == held.toastId else { return }
        dismissToast()
    }

    /// Runs the held action once its toast is no longer shown.
    func commitHeldActionIfGone() {
        guard let held = heldAction, toast?.id != held.toastId else { return }
        heldAction = nil
        undoDeadline?.cancel()
        held.commit()
    }

    /// Something removed here that the host has not confirmed yet: a source removal sent and
    /// not yet answered by the new list or an error, or an idea dismissed here that the host
    /// does not yet list as dismissed (its dismissal still held by the toast, or sent).
    public var awaitsHostAnswer: Bool {
        !projectSources.removalsInFlight.isEmpty || !(projectPage?.dismissing.isEmpty ?? true)
    }

    /// A message could not be written to the host: a removal it carried comes back.
    public func sendFailed(_ message: ClientMessage) {
        switch message {
        case .removeProjectSource(let path, _):
            projectSources.removalFailed(path, reason: Self.sourcesOfflineMessage)
        case .dismissIdea(let id, _):
            projectPage?.restoreIdea(id)
        case .setMcpServersOff:
            mcpOff.refused()
        case .confirmMcpChange:
            mcp.linkLost()
        default:
            break
        }
    }

    /// Closes the toast `delay` from now, but no later than `undoMaxLife` after it appeared.
    private func armUndoDeadline(_ held: HeldAction, after delay: Duration) {
        undoDeadline?.cancel()
        let deadline = min(ContinuousClock.now + delay, held.shownAt + undoMaxLife)
        let id = held.toastId
        undoDeadline = Task { [weak self] in
            guard (try? await Task.sleep(until: deadline, clock: .continuous)) != nil else { return }
            self?.expireUndoToast(id)
        }
    }

    /// The deadline of toast `id` passed: it closes, unless a newer toast replaced it.
    func expireUndoToast(_ id: UUID) {
        guard toast?.id == id else { return }
        dismissToast()
    }
}
