import AppKit
import SwiftUI

/// What a key in a text editor asks for, independent of who handles it. AppKit turns keys
/// into selectors (`insertNewline:`, `moveUp:`, …); this names the few an editor cares
/// about. Return submits; Shift-Return and Option-Return insert a line.
enum EditorCommand: Equatable, Sendable {
    case submit, newline, next, previous, up, down, cancel

    init?(_ selector: Selector, shift: Bool, option: Bool) {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            self = shift || option ? .newline : .submit
        case #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)), #selector(NSResponder.insertLineBreak(_:)):
            // Control-Return (`insertLineBreak:`) is a line break too: Return already sends
            // into a running turn, so there is no "send now".
            self = .newline
        case #selector(NSResponder.insertTab(_:)):
            self = .next
        case #selector(NSResponder.insertBacktab(_:)):
            self = .previous
        case #selector(NSResponder.moveUp(_:)):
            self = .up
        case #selector(NSResponder.moveDown(_:)):
            self = .down
        case #selector(NSResponder.cancelOperation(_:)), #selector(NSResponder.complete(_:)):
            self = .cancel
        default:
            return nil
        }
    }
}

/// The editors' text view (New session prompt and composer). It reports when it gains or
/// loses the keyboard, and remembers the modifiers of the key it is handling, so Shift-Return
/// is told from Return even for events that did not come through the app's event queue.
final class ComposerTextView: NSTextView {
    var onFocusChange: ((Bool) -> Void)?
    private(set) var keyFlags: NSEvent.ModifierFlags?
    /// The key being handled is held down: a held Return sends once.
    var keyIsRepeat = false
    /// Whether the editor should have the keyboard: taken as soon as the view is in a
    /// window (the first update runs before it is).
    var wantsKeyboard = false
    /// The width the whole text was last wrapped at by `fittingHeight`; any change of the
    /// view's width forgets it.
    fileprivate var wrappedWidth: CGFloat?
    /// Times `fittingHeight` re-wrapped the whole text: once per new width, never per key.
    private(set) var rewrapCount = 0

    override func setFrameSize(_ newSize: NSSize) {
        if newSize.width != frame.width {
            wrappedWidth = nil
        }
        super.setFrameSize(newSize)
    }

    /// Whether the caret is on the first and on the last line as laid out (a wrapped line
    /// counts as a line); nil while text is selected or an input method composes.
    func caretEdges() -> (first: Bool, last: Bool)? {
        let selected = selectedRange()
        guard selected.length == 0, !hasMarkedText() else { return nil }
        let length = (string as NSString).length
        guard length > 0 else { return (true, true) }
        let layout = layoutManager!
        layout.ensureLayout(for: textContainer!)
        let caret = lineTop(at: selected.location, in: layout, length: length)
        return (caret <= lineTop(at: 0, in: layout, length: length), caret >= lineTop(at: length, in: layout, length: length))
    }

    /// The top of the line the caret at `index` sits on; past a final line break, the empty
    /// line after it.
    private func lineTop(at index: Int, in layout: NSLayoutManager, length: Int) -> CGFloat {
        if index >= length, !layout.extraLineFragmentRect.isEmpty {
            return layout.extraLineFragmentRect.minY
        }
        let glyph = layout.glyphIndexForCharacter(at: min(index, length - 1))
        return layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY
    }

    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        onFocusChange?(became)
        return became
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        onFocusChange?(!resigned)
        return resigned
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if wantsKeyboard, let window, window.firstResponder !== self {
            window.makeFirstResponder(self)
        }
    }

    override func keyDown(with event: NSEvent) {
        keyFlags = event.modifierFlags
        keyIsRepeat = event.isARepeat
        super.keyDown(with: event)
        keyFlags = nil
        keyIsRepeat = false
    }

    // MARK: Attachments (the composer only)

    /// Takes a paste's or a drop's attachments; true when it did. Nil: plain text only.
    var onPasteboard: ((NSPasteboard) -> Bool)?
    /// The pasteboard ⌘V reads (tests use their own).
    var pasteboard: NSPasteboard = .general

    /// The view takes attachments and `pasteboard` offers some.
    func takesAttachments(from pasteboard: NSPasteboard) -> Bool {
        onPasteboard != nil && isEditable && AttachmentPasteboard.offersAttachments(pasteboard)
    }

    /// A screenshot or copied files become attachments; anything else pastes as text, read
    /// from `pasteboard` (what `NSTextView.paste` does with the general one).
    override func paste(_ sender: Any?) {
        if takesAttachments(from: pasteboard), onPasteboard?(pasteboard) == true { return }
        _ = readSelection(from: pasteboard)
    }

    /// Paste stays enabled for a pasteboard that holds only an image (a plain-text view
    /// would otherwise grey it out, and ⌘V would do nothing).
    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(paste(_:)), takesAttachments(from: pasteboard) { return true }
        // Plain text is judged on the pasteboard `paste` reads (AppKit's own check reads the
        // general one, so a test's private pasteboard depended on the user's clipboard).
        if item.action == #selector(paste(_:)) {
            return isEditable && pasteboard.canReadObject(forClasses: [NSString.self], options: nil)
        }
        return super.validateUserInterfaceItem(item)
    }

    override var acceptableDragTypes: [NSPasteboard.PasteboardType] {
        super.acceptableDragTypes + AttachmentPasteboard.dragTypes
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        takesAttachments(from: sender.draggingPasteboard) ? .copy : super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        takesAttachments(from: sender.draggingPasteboard) ? .copy : super.draggingUpdated(sender)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let dragged = sender.draggingPasteboard
        if takesAttachments(from: dragged), onPasteboard?(dragged) == true { return true }
        return super.performDragOperation(sender)
    }

    /// A plain-text, TextKit 1 view (so its height can be measured), sized by its scroll view.
    static func make(font: NSFont, width: CGFloat, height: CGFloat) -> ComposerTextView {
        let textView = ComposerTextView(usingTextLayoutManager: false)
        textView.frame = CGRect(x: 0, y: 0, width: width, height: height)
        textView.font = font
        textView.textColor = NSColor(Palette.textPrimary)
        textView.insertionPointColor = NSColor(Palette.accent)
        textView.drawsBackground = false
        textView.isRichText = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.maxSize = CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        return textView
    }

    /// A borderless, transparent scroll view around `textView` (it scrolls past the cap).
    static func scrollView(around textView: NSTextView) -> NSScrollView {
        let scrollView = ComposerScrollView()
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.documentView = textView
        return scrollView
    }

    /// The width text wraps at inside a scroll view `width` wide: a classic (always shown)
    /// scroller takes its width from it, an overlay scroller nothing.
    static func textWidth(in width: CGFloat, scrollerStyle: NSScroller.Style) -> CGFloat {
        let scroller = scrollerStyle == .legacy ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0
        return max(width - scroller, 1)
    }

    /// Gives `textView` exactly `width` (the text wraps at its own width: a stale, narrower one
    /// wrapped early while the editor grew late) and returns the height it then needs.
    static func fit(_ textView: ComposerTextView, width: CGFloat, lines: ClosedRange<Int>) -> CGFloat {
        textView.setFrameSize(CGSize(width: width, height: textView.frame.height))
        // SwiftUI may measure at a width it does not place the editor at (beside a list, it
        // probes wider ones): the scroll view puts the text back to its own width on layout.
        textView.enclosingScrollView?.needsLayout = true
        return fittingHeight(of: textView, width: width, lines: lines)
    }

    /// The height `textView` needs at `width`, between `lines` lines of its font. Typing
    /// costs only what changed: the whole text is wrapped again only at a new width.
    static func fittingHeight(of textView: ComposerTextView, width: CGFloat, lines: ClosedRange<Int>) -> CGFloat {
        let layout = textView.layoutManager!
        let container = textView.textContainer!
        let width = max(width, 1)
        container.containerSize = CGSize(width: width, height: .greatestFiniteMagnitude)
        // A new width does not re-wrap text already laid out: measure the text as it wraps now.
        // An edit re-lays out its own range by itself.
        if textView.wrappedWidth != width {
            textView.wrappedWidth = width
            textView.rewrapCount += 1
            layout.invalidateLayout(forCharacterRange: NSRange(location: 0, length: (textView.string as NSString).length), actualCharacterRange: nil)
        }
        layout.ensureLayout(for: container)
        let line = layout.defaultLineHeight(for: textView.font!)
        let used = layout.usedRect(for: container).height
        let low = line * CGFloat(lines.lowerBound)
        let high = line * CGFloat(lines.upperBound)
        return min(max(used, low), high).rounded(.up)
    }
}

/// The shared half of an editor's coordinator: turns the text view's commands into
/// `EditorCommand`s, inserts new lines itself, and hands the rest to `handle(_:)`.
@MainActor
protocol EditorCommandHandling: AnyObject {
    var textView: ComposerTextView { get }
    /// Handles a command other than `.newline`; false lets the text view do its default.
    func handle(_ command: EditorCommand) -> Bool
}

extension EditorCommandHandling {
    /// For `NSTextViewDelegate.textView(_:doCommandBy:)`: reads the key's modifiers.
    func perform(_ selector: Selector) -> Bool {
        let flags = textView.keyFlags ?? NSApp?.currentEvent?.modifierFlags ?? []
        return perform(selector, shift: flags.contains(.shift), option: flags.contains(.option))
    }

    func perform(_ selector: Selector, shift: Bool, option: Bool = false) -> Bool {
        guard let command = EditorCommand(selector, shift: shift, option: option) else { return false }
        // A held Return sends (or accepts) once, and a held Tab accepts once; the repeats do
        // nothing (they would send again, or move focus out of the editor).
        if command == .submit || command == .next, textView.keyIsRepeat {
            return true
        }
        if command == .newline {
            textView.insertNewlineIgnoringFieldEditor(nil)
            return true
        }
        return handle(command)
    }

    /// Shows `text` unless the view already does (keeps the caret while typing). Text added
    /// after what the view shows (a taken-back message) is appended, so the caret, the
    /// selection and an input method's composition stay where they are.
    func show(_ text: String) {
        let shown = textView.string
        guard shown != text else { return }
        guard !shown.isEmpty, text.hasPrefix(shown) else {
            textView.string = text
            return
        }
        let selection = textView.selectedRanges
        textView.textStorage?.append(NSAttributedString(string: String(text.dropFirst(shown.count)), attributes: textView.typingAttributes))
        textView.selectedRanges = selection
    }

    /// Gives `textView` the keyboard when `isActive`, and takes it back when not.
    static func syncFocus(_ textView: NSTextView, isActive: Bool) {
        guard let window = textView.window else { return }
        let focused = window.firstResponder === textView
        if isActive, !focused {
            window.makeFirstResponder(textView)
        } else if !isActive, focused {
            window.makeFirstResponder(nil)
        }
    }
}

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
/// with no selection) go to `onRecall` when no list took them; it returns false when there
/// is no prompt that way, and the key then moves the caret as usual.
struct ComposerEditor: NSViewRepresentable {
    @Binding var text: String
    @Binding var isFocused: Bool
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
        coordinator.applyFocusRequest(isFocused && isEnabled)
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

    /// After the current update: the change may come from `updateNSView` itself.
    func focusChanged(_ focused: Bool) {
        let binding = parent.$isFocused
        DispatchQueue.main.async { [weak self] in
            binding.wrappedValue = focused
            // The model now asks for what the view already is: a later change of the request
            // (even one merged into the same update) is then seen as a change.
            self?.lastFocusRequest = focused
        }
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
        case .newline:
            return false
        }
        return true
    }

    /// ↑ on the first line or ↓ on the last: the previous or next prompt, when there is one.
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
