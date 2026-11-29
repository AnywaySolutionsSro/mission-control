import AppKit
import SwiftUI

/// The New session panel's first prompt: the composer's AppKit text view (`ComposerEditor`),
/// because SwiftUI's text fields cannot tell Return (start the session) from Shift-Return
/// (a new line). It takes the keyboard while the prompt is the panel's step and gives it back after.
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
        ComposerTextView.scrollView(around: textView)
    }
}

/// The prompt's text view is the composer's.
typealias PromptTextView = ComposerTextView

/// Keeps the text view and the model in step, and turns the editor's commands into the
/// panel's: Return starts, Shift-Return inserts a line, Tab and Shift-Tab change step,
/// Escape cancels.
@MainActor
final class PromptEditorCoordinator: NSObject, NSTextViewDelegate, EditorCommandHandling {
    var model: AppModel
    let textView: ComposerTextView

    init(model: AppModel) {
        self.model = model
        textView = ComposerTextView.make(font: NSFont.systemFont(ofSize: 13), width: 360, height: 60)
        super.init()
        textView.string = model.newSessionPrompt
        textView.delegate = self
        // Weak: the text view can outlive its coordinator, and report focus as it goes.
        textView.onFocusChange = { [weak self] focused in
            self?.model.promptFocusChanged(focused)
        }
    }

    /// Shows the model's prompt (it is cleared after a start) and moves the keyboard.
    func sync(isActive: Bool) {
        show(model.newSessionPrompt)
        Self.syncFocus(textView, isActive: isActive)
    }

    func textDidChange(_ notification: Notification) {
        model.newSessionPrompt = textView.string
    }

    func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        perform(selector)
    }

    func handle(_ command: EditorCommand) -> Bool {
        switch command {
        case .submit:
            model.submitNewSession()
        case .next:
            model.moveNewSessionStep(by: 1)
        case .previous:
            model.moveNewSessionStep(by: -1)
        case .cancel:
            _ = model.perform(.cancel)
        case .up, .down, .newline, .sendNow:
            return false
        }
        return true
    }
}
