import Foundation
import MCProtocol
import SwiftUI
@testable import MCUI

/// Plays key chords and typed text into an `AppModel` the way the window delivers them
/// (spec §8a.6), and counts the chords. Typed text is not counted: the spec counts the steps
/// beyond the text itself.
///
/// The keyboard goes where the app sends it:
/// - the New session panel takes every key (`PromptEditor` in its prompt step, the panel's
///   key catcher otherwise);
/// - the note field of a denied card takes text, Return (`submitReply`) and Escape;
/// - the composer, when it has focus, takes text and the editor's keys (Return, Tab, ⇧⇥,
///   Escape, the arrows) in `Composer.handleKey`'s order: the `@` picker, the `/` list, the
///   key router, then the editor's own (Return sends, ↑/↓ recall);
/// - every other chord goes to `AppModel.handle`, as the window's key handler and the menus
///   do.
@MainActor
struct KeyScript {
    enum Step: Equatable {
        case press(KeyInput)
        case type(String)
    }

    /// The brief's form: the chords in order, and each text typed in just before the first
    /// chord that accepts something (Return or Tab), or after the last chord when none does.
    static func run(_ chords: [KeyInput], typing: [String] = [], on model: AppModel) -> (chords: Int, outbox: [ClientMessage]) {
        run(steps(chords, typing: typing), on: model)
    }

    static func steps(_ chords: [KeyInput], typing: [String]) -> [Step] {
        let text = typing.map(Step.type)
        guard let accept = chords.firstIndex(where: { $0 == .return || $0 == .tab }) else {
            return chords.map(Step.press) + text
        }
        return chords[..<accept].map(Step.press) + text + chords[accept...].map(Step.press)
    }

    /// Plays `steps`; returns the chords pressed and what the model sent meanwhile, without
    /// the timeline watches it keeps up by itself.
    static func run(_ steps: [Step], on model: AppModel) -> (chords: Int, outbox: [ClientMessage]) {
        let recorded = Recorded()
        let previous = model.onSend
        model.onSend = { message in
            recorded.messages.append(message)
            previous(message)
        }
        defer { model.onSend = previous }
        let keyboard = Keyboard(model: model)
        var chords = 0
        for step in steps {
            switch step {
            case .press(let input):
                chords += 1
                keyboard.press(input)
            case .type(let text):
                keyboard.type(text)
            }
        }
        return (chords, recorded.messages.filter { !$0.isWatch })
    }

    private final class Recorded {
        var messages: [ClientMessage] = []
    }
}

/// Where each key lands. Keeps the `/` list's state, which lives in the composer view.
@MainActor
final class Keyboard {
    let model: AppModel
    private var suggestions = SlashSuggestions()

    init(model: AppModel) {
        self.model = model
    }

    func press(_ input: KeyInput) {
        if model.isComposingSession {
            return newSessionPress(input)
        }
        if model.isReplying {
            return replyPress(input)
        }
        if case .composer(let id) = model.focus.current {
            if let command = Self.editorCommand(input) {
                return composerPress(command, in: id)
            }
            // A printable key is the text view's: it types.
            if input.modifiers.subtracting(.shift).isEmpty, input.key.unicodeScalars.allSatisfy({ $0.value >= 0x20 }) {
                return insert(input.key, in: id)
            }
        }
        _ = model.handle(input)
    }

    func type(_ text: String) {
        if model.isComposingSession {
            if model.newSessionStep == .prompt {
                model.newSessionPrompt += text
            } else {
                text.forEach { _ = model.handle(.character($0)) }
            }
            return
        }
        if model.isReplying {
            model.replyDraft += text
            return
        }
        for character in text {
            if case .composer(let id) = model.focus.current {
                insert(character, in: id)
            } else {
                // Rule 5: a printable key on the conversation goes to the composer.
                _ = model.handle(.character(character))
            }
        }
    }

    /// The editor's command for a key the composer's text view handles itself.
    static func editorCommand(_ input: KeyInput) -> EditorCommand? {
        switch input {
        case .return: .submit
        case .tab: .next
        case .backtab: .previous
        case .escape: .cancel
        case .up: .up
        case .down: .down
        case .right: .right
        default: nil
        }
    }

    // MARK: The composer

    private func insert(_ character: Character, in id: String) {
        let text = model.composerDraft(for: id) + String(character)
        model.typed(text, in: id)
        caretToEnd(of: text, in: id)
    }

    /// The editor reports the caret after each change, as `SessionView.mentions` passes it on.
    private func caretToEnd(of text: String, in id: String) {
        let caret = text.utf16.count
        model.noteComposerCaret(sessionId: id, text: text, caret: caret)
        model.composerCaretMoved(sessionId: id, text: text, caret: caret)
    }

    /// `Composer.handleKey`, then `ComposerEditor.handle`'s own keys.
    private func composerPress(_ command: EditorCommand, in id: String) {
        let text = model.composerDraft(for: id)
        if MentionActions(model: model, sessionId: id).key(command) {
            return
        }
        if let outcome = suggestions.handle(command, text: text, items: listing(text, in: id)) {
            suggestions = outcome.state
            if let replacement = outcome.text {
                model.typed(replacement, in: id)
                caretToEnd(of: replacement, in: id)
            }
            return
        }
        if model.composerKey(command) {
            return
        }
        switch command {
        case .submit where text.contains(where: { !$0.isWhitespace }):
            model.sendComposer()
        case .up, .down:
            _ = model.recallByKey(command == .up ? .previous : .next, in: id)
        default:
            break
        }
    }

    private func listing(_ text: String, in id: String) -> [PaletteRow] {
        guard !model.isShowingRecalled(text, in: id) else { return [] }
        return suggestions.listing(for: text, index: model.paletteIndex(for: id)).rows
    }

    // MARK: Fields

    private func replyPress(_ input: KeyInput) {
        if input == .return {
            model.submitReply()
        } else {
            _ = model.handle(input)
        }
    }

    /// `PromptEditor.handle` in the prompt step; the panel's key catcher elsewhere.
    private func newSessionPress(_ input: KeyInput) {
        guard model.newSessionStep == .prompt, let command = Self.editorCommand(input) else {
            _ = model.handle(input)
            return
        }
        switch command {
        case .submit: model.submitNewSession()
        case .next: model.moveNewSessionStep(by: 1)
        case .previous: model.moveNewSessionStep(by: -1)
        case .cancel: _ = model.perform(.cancel)
        case .up, .down, .newline, .right: break
        }
    }
}
