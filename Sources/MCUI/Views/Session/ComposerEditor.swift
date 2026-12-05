import AppKit
import SwiftUI

/// A multi-line text editor that knows Return from Shift-Return, which SwiftUI's text fields
/// cannot tell apart. It grows from one to ten lines, then scrolls.
///
/// Keys: Return calls `onSubmit`; Shift-Return, Option-Return and Control-Return insert a
/// line; Escape gives
/// the keyboard back (`isFocused` turns false); Tab and Shift-Tab move to the next and
/// previous key view. `onCommand` sees every command first (↑/↓/Tab/Return/Escape for a
/// suggestion list) and returns true when it used it.
///
/// A new `caretRequest` shows `text` with the caret at its end (a completion replaced the
/// word being typed), or at `caret`'s offset when `caret` names that text (a mention went in
/// mid-text); otherwise text the model adds keeps the caret where it is.
///
/// `onCaret` hears the text and the caret (UTF-16) whenever the user moves the caret or
/// types; the caret is nil while text is selected or an input method composes. `chips` are
/// the UTF-16 ranges drawn as mention chips (tinted, the text unchanged).
///
/// `selection` is the draft's caret or selection, restored once when the editor appears
/// (switching back to a session); `onSelection` hears every later change of it, the
/// editor's own placements included. ↑ on the first line and ↓ on the last (as laid out,
/// with no selection) go to `onRecall` when no list took them, a recalled multi-line
/// prompt included; `onRecall` returns false when there is no prompt that way, and the key
/// then moves the caret as usual.
struct ComposerEditor: NSViewRepresentable {
    @Binding var text: String
    @Binding var isFocused: Bool
    /// In a session fading out after a switch (`SessionLeaving`): never asks for the keyboard.
    @Environment(\.sessionIsLeaving) var isLeaving
    var isEnabled = true
    var caretRequest = 0
    var caret: ComposerCaret?
    let onSubmit: () -> Void
    let onCommand: (EditorCommand) -> Bool
    /// Paste and drop hand the pasteboard here first (attachments); nil keeps plain text.
    var onPasteboard: ((NSPasteboard) -> Bool)?
    var onCaret: ((String, Int?) -> Void)?
    var chips: [NSRange] = []
    var selection: Range<Int>?
    var onSelection: ((Range<Int>) -> Void)?
    var onRecall: ((PromptRecall) -> Bool)?
    /// ⌥↑ / ⌥↓ (a Supervisor thread's cards); nil leaves them to the text view.
    var onOptionArrow: ((KeyInput) -> Bool)?
    /// A click in the text (`ComposerTextView.onClick`).
    var onClick: (() -> Void)?

    static let font = NSFont.systemFont(ofSize: 14)
    static let lines = 1...10

    func makeCoordinator() -> ComposerEditorCoordinator {
        ComposerEditorCoordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        ComposerTextView.scrollView(around: context.coordinator.textView)
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        coordinator.isUpdating = true
        if coordinator.caretRequest != caretRequest {
            coordinator.caretRequest = caretRequest
            coordinator.place(text, caret: caret?.text == text ? caret : nil)
        } else {
            coordinator.show(text)
        }
        coordinator.isUpdating = false
        coordinator.drawChips(chips)
        coordinator.textView.isEditable = isEnabled
        coordinator.textView.onPasteboard = onPasteboard
        coordinator.textView.onOptionArrow = onOptionArrow
        coordinator.textView.onClick = onClick
        // A session fading out after a switch never takes the keyboard from the new one.
        coordinator.applyFocusRequest(isFocused && isEnabled && !isLeaving)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        let width = proposal.replacingUnspecifiedDimensions().width
        let textWidth = ComposerTextView.textWidth(in: width, scrollerStyle: nsView.scrollerStyle)
        let height = ComposerTextView.fit(context.coordinator.textView, width: textWidth, lines: Self.lines)
        return CGSize(width: width, height: height)
    }
}

/// Keeps a `ComposerEditor`'s text view and bindings in step.
@MainActor
final class ComposerEditorCoordinator: NSObject, NSTextViewDelegate, EditorCommandHandling {
    var parent: ComposerEditor
    let textView: ComposerTextView
    /// The last `ComposerEditor.caretRequest` acted on.
    var caretRequest: Int
    /// True while `place` changes the text: the change is the model's, not the user's.
    private var isPlacing = false
    /// True while `updateNSView` shows the model's text: caret moves are not reported back.
    var isUpdating = false
    /// The chip ranges drawn now.
    private(set) var chipRanges: [NSRange] = []

    /// The focus the model last asked for. Focus moves only when the model's request changes:
    /// the view's own report of a click reaches the model a moment later, and an update in
    /// between still carries the old request — it must not take the keyboard back from the
    /// user (a click into the composer did nothing).
    private(set) var lastFocusRequest: Bool?

    func applyFocusRequest(_ wanted: Bool) {
        textView.wantsKeyboard = wanted
        guard wanted != lastFocusRequest else { return }
        lastFocusRequest = wanted
        Self.syncFocus(textView, isActive: wanted)
    }

    init(parent: ComposerEditor) {
        self.parent = parent
        textView = ComposerTextView.make(font: ComposerEditor.font, width: 480, height: 20)
        caretRequest = parent.caretRequest
        super.init()
        textView.string = parent.text
        if let selection = parent.selection {
            let range = Draft.clamped(selection, length: (parent.text as NSString).length)
            textView.setSelectedRange(NSRange(location: range.lowerBound, length: range.count))
        }
        textView.delegate = self
        textView.setAccessibilityLabel("Message")
        // Weak: the text view can outlive its coordinator, and report focus as it goes.
        textView.onFocusChange = { [weak self] focused in
            self?.focusChanged(focused)
        }
    }

    /// The focus change the text view reported and the model has not heard yet; a later
    /// change replaces it.
    private(set) var pendingFocus: Bool?
    /// The window the text view was in when it reported `pendingFocus`.
    private weak var reportWindow: NSWindow?

    /// Reaches the model after the current update: the change may come from `updateNSView`
    /// itself. The coordinator is held until then, so a composer that goes in this update
    /// still reports that it lost the keyboard.
    func focusChanged(_ focused: Bool) {
        pendingFocus = focused
        reportWindow = textView.window
        DispatchQueue.main.async {
            self.deliverFocus()
        }
    }

    /// Tells the model the focus change still pending, if any. Every session composer
    /// shares one flag (`AppModel.isComposerFocused`), so a report is dropped when, by the
    /// time it lands, another session composer holds the keyboard of the window this one
    /// reported from: it is stale (the composer of the session left on a switch), and
    /// writing it would make the new composer give the keyboard away at the next update.
    func deliverFocus() {
        guard let focused = pendingFocus else { return }
        pendingFocus = nil
        if let holder = reportWindow?.firstResponder as? ComposerTextView, holder !== textView,
           holder.delegate is ComposerEditorCoordinator {
            return
        }
        parent.isFocused = focused
        // The model now asks for what the view already is: a later change of the request
        // (even one merged into the same update) is then seen as a change.
        lastFocusRequest = focused
    }

    func textDidChange(_ notification: Notification) {
        guard !isPlacing else { return }
        // The caret first: an edit that leaves it where it was (a forward delete) still
        // re-reads the `@word`, and the model checks the new text against the new caret.
        reportCaret()
        parent.text = textView.string
        // The selection after the text, so it is kept against the text it belongs to.
        reportSelection()
    }

    /// Shows `text` with the caret at `offset` (UTF-16, clamped), or at its end when nil. An
    /// input method's composition still open is ended first, so no marked text is left over
    /// the word the completion replaced.
    func place(_ text: String, at offset: Int? = nil) {
        isPlacing = true
        defer { isPlacing = false }
        if textView.hasMarkedText() {
            textView.inputContext?.discardMarkedText()
            textView.unmarkText()
        }
        if textView.string != text {
            textView.string = text
        }
        let length = (text as NSString).length
        textView.setSelectedRange(NSRange(location: min(max(offset ?? length, 0), length), length: 0))
    }

    /// The caret or selection moved: the parent keeps it. When the user moved it or typed,
    /// the parent also hears the text and where the caret is.
    func textViewDidChangeSelection(_ notification: Notification) {
        reportSelection()
        reportCaret()
    }

    /// Every change of the caret or selection, the editor's own placements included.
    private func reportSelection() {
        let selected = textView.selectedRange()
        parent.onSelection?(selected.location..<(selected.location + selected.length))
    }

    private func reportCaret() {
        guard !isPlacing, !isUpdating, let onCaret = parent.onCaret else { return }
        let selected = textView.selectedRange()
        onCaret(textView.string, selected.length == 0 && !textView.hasMarkedText() ? selected.location : nil)
    }

    /// Shows the model's `caret.text`: through `caret.edit` when the view shows exactly the
    /// text it was made from, as one undoable change (`shouldChangeText`,
    /// `replaceCharacters`, `didChangeText`), so ⌘Z gives back what was typed; otherwise as
    /// `place` does. The caret then goes to `caret.offset`.
    func place(_ text: String, caret: ComposerCaret?) {
        guard let caret, let edit = caret.edit else { return place(text, at: caret?.offset) }
        isPlacing = true
        defer { isPlacing = false }
        if textView.hasMarkedText() {
            textView.inputContext?.discardMarkedText()
            textView.unmarkText()
        }
        let range = NSRange(location: edit.location, length: edit.length)
        if textView.string == edit.before, textView.shouldChangeText(in: range, replacementString: edit.replacement) {
            textView.breakUndoCoalescing()
            textView.replaceCharacters(in: range, with: edit.replacement)
            textView.didChangeText()
        }
        if textView.string != text {
            textView.string = text
        }
        let length = (text as NSString).length
        textView.setSelectedRange(NSRange(location: min(max(caret.offset, 0), length), length: 0))
    }

    /// Tints `ranges` as chips (the layout manager's temporary attributes: the text and its
    /// undo stay as typed), drawn again on every update while there are any, since editing
    /// the text moves or clears them. Ranges past the text are left out.
    func drawChips(_ ranges: [NSRange]) {
        guard !(ranges.isEmpty && chipRanges.isEmpty), let layout = textView.layoutManager else { return }
        chipRanges = ranges
        MentionChips.draw(ranges, in: layout, length: (textView.string as NSString).length)
    }

    func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        perform(selector)
    }

    func handle(_ command: EditorCommand) -> Bool {
        if parent.onCommand(command) {
            return true
        }
        switch command {
        case .submit:
            parent.onSubmit()
        case .cancel:
            parent.isFocused = false
            textView.window?.makeFirstResponder(nil)
        case .next:
            textView.window?.selectNextKeyView(nil)
        case .previous:
            textView.window?.selectPreviousKeyView(nil)
        case .up, .down:
            return recall(command == .up ? .previous : .next)
        case .newline, .right:
            return false
        }
        return true
    }

    /// ↑ on the first line or ↓ on the last: the previous or next prompt, when there is one.
    /// A recalled multi-line prompt too: its other lines move the caret.
    func recall(_ step: PromptRecall) -> Bool {
        guard let onRecall = parent.onRecall, let edges = textView.caretEdges(),
              step == .previous ? edges.first : edges.last else { return false }
        return onRecall(step)
    }
}

/// Keeps its text view exactly as wide as its visible area whenever it lays out, so the text
/// always wraps at the width the editor really has (a proposal SwiftUI later narrows, or an
/// autoresizing margin from the first size, wrapped it wider or narrower than shown).
final class ComposerScrollView: NSScrollView {
    override func tile() {
        super.tile()
        guard let textView = documentView, textView.frame.width != contentSize.width else { return }
        textView.setFrameSize(CGSize(width: contentSize.width, height: textView.frame.height))
    }
}
