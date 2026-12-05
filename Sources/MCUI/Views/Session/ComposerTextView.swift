import AppKit
import SwiftUI

/// What a key in a text editor asks for, independent of who handles it. AppKit turns keys
/// into selectors (`insertNewline:`, `moveUp:`, …); this names the few an editor cares
/// about. Return submits; Shift-Return and Option-Return insert a line.
enum EditorCommand: Equatable, Sendable {
    case submit, newline, next, previous, up, down, cancel
    /// → (a completion is accepted with the caret at the end of the text).
    case right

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
        case #selector(NSResponder.moveRight(_:)):
            self = .right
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
    /// Lays the text out at the widths SwiftUI asks about, apart from the view (`fittingHeight`).
    fileprivate lazy var measurer = TextMeasurer(storage: textStorage!, padding: textContainer!.lineFragmentPadding)
    /// Times `fittingHeight` re-wrapped the whole text: once per new width asked about,
    /// never per key, and never because the view itself was laid out at another width.
    var rewrapCount: Int { measurer.rewrapCount }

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

    /// A click in the text (the Supervisor page puts away what is shown over its thread),
    /// told before the text view handles it. Focus given in code never calls it.
    var onClick: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
        onClick?()
        super.mouseDown(with: event)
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

    /// ⌥↑ / ⌥↓, as a key the catalog names (`KeyInput` with ⌥ and the arrow), before the text
    /// view moves the caret by a paragraph: true when a Supervisor thread took it (a card).
    var onOptionArrow: ((KeyInput) -> Bool)?

    /// The key `event` is, when it is ⌥↑ or ⌥↓ and nothing else.
    static func optionArrow(_ event: NSEvent) -> KeyInput? {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        guard modifiers == .option else { return nil }
        switch event.keyCode {
        case 126: return KeyInput(key: KeyEquivalent.upArrow.character, modifiers: .option)
        case 125: return KeyInput(key: KeyEquivalent.downArrow.character, modifiers: .option)
        default: return nil
        }
    }

    override func keyDown(with event: NSEvent) {
        if let key = Self.optionArrow(event), onOptionArrow?(key) == true { return }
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

    /// The height `textView` needs at `width`, between `lines` lines of its font. Measuring
    /// changes nothing on screen: SwiftUI asks about widths it never places the editor at
    /// (beside a list it probes wider ones, and the window's minimum size asks too). Before
    /// FEEL2 the text view took each width asked about and its scroll view was marked for
    /// layout, so every window layout pass changed the views and re-wrapped the whole draft
    /// twice. The text view takes its width from its scroll view alone (`ComposerScrollView.tile`).
    static func fit(_ textView: ComposerTextView, width: CGFloat, lines: ClosedRange<Int>) -> CGFloat {
        fittingHeight(of: textView, width: width, lines: lines)
    }

    /// The height `textView` needs at `width`, between `lines` lines of its font. Typing
    /// costs only what changed: the whole text is wrapped again only at a new width.
    static func fittingHeight(of textView: ComposerTextView, width: CGFloat, lines: ClosedRange<Int>) -> CGFloat {
        let used = textView.measurer.usedHeight(at: max(width, 1))
        let line = textView.layoutManager!.defaultLineHeight(for: textView.font!)
        let low = line * CGFloat(lines.lowerBound)
        let high = line * CGFloat(lines.upperBound)
        return min(max(used, low), high).rounded(.up)
    }
}

/// A second layout of a text view's own text, in a container of its own: it wraps the text
/// at any width without touching the view, its frame or its layout. It follows every edit of
/// the shared text storage by itself, and wraps the whole text again only at a new width.
@MainActor
final class TextMeasurer {
    private let layout = NSLayoutManager()
    private let container: NSTextContainer
    private var width: CGFloat?
    private(set) var rewrapCount = 0

    init(storage: NSTextStorage, padding: CGFloat) {
        container = NSTextContainer(size: CGSize(width: 1, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = padding
        layout.backgroundLayoutEnabled = false
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
    }

    /// The height the text takes wrapped at `width`.
    func usedHeight(at width: CGFloat) -> CGFloat {
        if self.width != width {
            self.width = width
            rewrapCount += 1
            container.size = CGSize(width: width, height: .greatestFiniteMagnitude)
        }
        layout.ensureLayout(for: container)
        return layout.usedRect(for: container).height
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
        // A held Return sends (or accepts) once, a held Tab accepts once and a held Escape
        // closes or interrupts once; the repeats do nothing (they would send again, move focus
        // out of the editor, or count as Esc Esc).
        if command == .submit || command == .next || command == .cancel, textView.keyIsRepeat {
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
