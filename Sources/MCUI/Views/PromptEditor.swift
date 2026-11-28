import AppKit
import SwiftUI

/// The New session panel's first prompt: an AppKit text view, because SwiftUI's text
/// fields cannot tell Return (start the session) from Shift-Return (a new line).
/// It takes the keyboard while the prompt is the panel's step and gives it back after.
struct PromptEditor: NSViewRepresentable {
    let model: AppModel
    let isActive: Bool

    func makeCoordinator() -> PromptEditorCoordinator {
        PromptEditorCoordinator(model: model)
    }

    func makeNSView(context: Context) -> NSScrollView {
        Self.scrollView(around: context.coordinator.textView)
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.model = model
        context.coordinator.sync(isActive: isActive)
    }

    static func scrollView(around textView: NSTextView) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.documentView = textView
        return scrollView
    }
}

/// The prompt's text view; it reports when it gains or loses the keyboard.
final class PromptTextView: NSTextView {
    var onFocusChange: ((Bool) -> Void)?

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
}

/// Keeps the text view and the model in step, and turns the editor's commands into the
/// panel's: Return starts, Shift-Return inserts a line, Tab and Shift-Tab change step,
/// Escape cancels.
@MainActor
final class PromptEditorCoordinator: NSObject, NSTextViewDelegate {
    var model: AppModel
    let textView: PromptTextView

    init(model: AppModel) {
        self.model = model
        textView = Self.makeTextView()
        super.init()
        textView.string = model.newSessionPrompt
        textView.delegate = self
        textView.onFocusChange = { [unowned self] focused in
            self.model.promptFocusChanged(focused)
        }
    }

    static func makeTextView() -> PromptTextView {
        let textView = PromptTextView(frame: CGRect(x: 0, y: 0, width: 360, height: 60))
        textView.font = NSFont.systemFont(ofSize: 13)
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

    /// Shows the model's prompt (it is cleared after a start) and moves the keyboard.
    func sync(isActive: Bool) {
        if textView.string != model.newSessionPrompt {
            textView.string = model.newSessionPrompt
        }
        Self.syncFocus(textView, isActive: isActive)
    }

    static func syncFocus(_ textView: NSTextView, isActive: Bool) {
        guard let window = textView.window else { return }
        let focused = window.firstResponder === textView
        if isActive, !focused {
            window.makeFirstResponder(textView)
        } else if !isActive, focused {
            window.makeFirstResponder(nil)
        }
    }

    func textDidChange(_ notification: Notification) {
        model.newSessionPrompt = textView.string
    }

    func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        perform(selector, shift: NSApp?.currentEvent?.modifierFlags.contains(.shift) == true)
    }

    func perform(_ selector: Selector, shift: Bool) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)) where shift:
            textView.insertNewlineIgnoringFieldEditor(nil)
        case #selector(NSResponder.insertNewline(_:)):
            model.submitNewSession()
        case #selector(NSResponder.insertTab(_:)):
            model.moveNewSessionStep(by: 1)
        case #selector(NSResponder.insertBacktab(_:)):
            model.moveNewSessionStep(by: -1)
        case #selector(NSResponder.cancelOperation(_:)), #selector(NSResponder.complete(_:)):
            _ = model.perform(.cancel)
        default:
            return false
        }
        return true
    }
}
