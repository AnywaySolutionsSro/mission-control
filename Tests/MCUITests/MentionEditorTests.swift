import AppKit
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// The editor's side of mentions: it reports the caret, puts the caret after an accepted
/// mention (ending an input method's composition first), and tints mention chips.
@MainActor
@Suite(.testWindows)
struct MentionEditorTests {
    final class Reports {
        var text = ""
        var carets: [Int?] = []
    }

    func coordinator(_ text: String, reports: Reports) -> ComposerEditorCoordinator {
        reports.text = text
        let editor = ComposerEditor(
            text: Binding(get: { reports.text }, set: { reports.text = $0 }), isFocused: .constant(false), onSubmit: {},
            onCommand: { _ in false }, onCaret: { _, caret in reports.carets.append(caret) })
        let coordinator = ComposerEditorCoordinator(parent: editor)
        coordinator.textView.string = text
        reports.carets = []
        return coordinator
    }

    @Test func typingAndMovingReportTheCaret() {
        let reports = Reports()
        let coordinator = coordinator("", reports: reports)
        coordinator.textView.insertText("@Ho", replacementRange: NSRange(location: 0, length: 0))
        #expect(reports.carets.last == 3)
        #expect(reports.text == "@Ho")
        coordinator.textView.setSelectedRange(NSRange(location: 1, length: 0))
        #expect(reports.carets.last == 1)
        // A selection is no caret.
        coordinator.textView.setSelectedRange(NSRange(location: 0, length: 2))
        #expect(reports.carets.last == .some(nil))
    }

    @Test func anInputMethodsCompositionIsNoCaret() {
        let reports = Reports()
        let coordinator = coordinator("@", reports: reports)
        coordinator.textView.setSelectedRange(NSRange(location: 1, length: 0))
        coordinator.textView.setMarkedText("k", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(reports.carets.last == .some(nil))
    }

    /// The model's own changes (an update, a placed completion) are not reported back.
    @Test func theModelsChangesAreNotReported() {
        let reports = Reports()
        let coordinator = coordinator("abc", reports: reports)
        coordinator.isUpdating = true
        coordinator.textView.setSelectedRange(NSRange(location: 1, length: 0))
        coordinator.isUpdating = false
        coordinator.place("@planner and more", at: 9)
        #expect(reports.carets.isEmpty)
    }

    /// A mention goes in mid-text: the caret lands after it; an offset past the end is the end.
    @Test func placeCanPutTheCaretMidText() {
        let reports = Reports()
        let coordinator = coordinator("ask @pla to check", reports: reports)
        coordinator.textView.setSelectedRange(NSRange(location: 8, length: 0))
        coordinator.textView.setMarkedText("n", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        coordinator.place("ask @planner to check", at: 13)
        #expect(!coordinator.textView.hasMarkedText())
        #expect(coordinator.textView.string == "ask @planner to check")
        #expect(coordinator.textView.selectedRange() == NSRange(location: 13, length: 0))
        coordinator.place("short", at: 99)
        #expect(coordinator.textView.selectedRange() == NSRange(location: 5, length: 0))
        coordinator.place("short", at: -3)
        #expect(coordinator.textView.selectedRange() == NSRange(location: 0, length: 0))
    }

    /// Accepting is one undoable change: ⌘Z gives back the `@word` as typed.
    @Test func undoGivesBackTheTypedWord() throws {
        let reports = Reports()
        let coordinator = coordinator("see @pla now", reports: reports)
        let window = TestWindow(contentRect: CGRect(x: 0, y: 0, width: 300, height: 100), styleMask: [], backing: .buffered, defer: true)
        window.contentView = coordinator.textView
        let undo = try #require(coordinator.textView.undoManager)
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        let edit = ComposerCaret.Edit(before: "see @pla now", location: 4, length: 4, replacement: "@planner")
        coordinator.place("see @planner now", caret: ComposerCaret(text: "see @planner now", offset: 13, edit: edit))
        undo.endUndoGrouping()
        #expect(coordinator.textView.string == "see @planner now")
        #expect(coordinator.textView.selectedRange() == NSRange(location: 13, length: 0))
        #expect(reports.carets.isEmpty)
        undo.undo()
        #expect(coordinator.textView.string == "see @pla now")
        window.contentView = nil
    }

    /// The view no longer shows the text the edit was made from: it shows the model's text.
    @Test func aStaleEditFallsBackToTheText() {
        let reports = Reports()
        let coordinator = coordinator("see @plaX", reports: reports)
        coordinator.textView.setMarkedText("n", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        let edit = ComposerCaret.Edit(before: "see @pla", location: 4, length: 4, replacement: "@planner ")
        coordinator.place("see @planner ", caret: ComposerCaret(text: "see @planner ", offset: 13, edit: edit))
        #expect(!coordinator.textView.hasMarkedText())
        #expect(coordinator.textView.string == "see @planner ")
        #expect(coordinator.textView.selectedRange() == NSRange(location: 13, length: 0))
        coordinator.place("abc", caret: nil)
        #expect(coordinator.textView.selectedRange() == NSRange(location: 3, length: 0))
        coordinator.place("abc", caret: ComposerCaret(text: "abc", offset: 1))
        #expect(coordinator.textView.selectedRange() == NSRange(location: 1, length: 0))
    }

    /// A forward delete leaves the caret where it is, and still re-reads the `@word`.
    @Test func aForwardDeleteReportsTheCaret() {
        let reports = Reports()
        let coordinator = coordinator("@plaX", reports: reports)
        coordinator.textView.setSelectedRange(NSRange(location: 4, length: 0))
        reports.carets = []
        coordinator.textView.deleteForward(nil)
        #expect(reports.text == "@pla")
        #expect(reports.carets.last == 4)
    }

    /// A held Tab accepts once: its repeats never reach the composer (or move focus).
    @Test func aHeldTabActsOnce() {
        var commands: [EditorCommand] = []
        let editor = ComposerEditor(
            text: .constant(""), isFocused: .constant(false), onSubmit: {},
            onCommand: { commands.append($0); return true })
        let coordinator = ComposerEditorCoordinator(parent: editor)
        coordinator.textView.keyIsRepeat = true
        #expect(coordinator.perform(#selector(NSResponder.insertTab(_:)), shift: false))
        #expect(coordinator.perform(#selector(NSResponder.insertNewline(_:)), shift: false))
        #expect(commands.isEmpty)
        coordinator.textView.keyIsRepeat = false
        #expect(coordinator.perform(#selector(NSResponder.insertTab(_:)), shift: false))
        #expect(commands == [.next])
    }

    @Test func chipsAreTintedAndCleared() throws {
        let reports = Reports()
        let coordinator = coordinator("see @planner now", reports: reports)
        let layout = try #require(coordinator.textView.layoutManager)
        func tinted(_ index: Int) -> Bool {
            layout.temporaryAttribute(.backgroundColor, atCharacterIndex: index, effectiveRange: nil) != nil
        }
        coordinator.drawChips([NSRange(location: 4, length: 8), NSRange(location: 40, length: 3)])
        #expect(tinted(4) && tinted(11))
        #expect(!tinted(3) && !tinted(12))
        coordinator.drawChips([])
        #expect(!tinted(4))
        #expect(coordinator.chipRanges.isEmpty)
        // Nothing drawn and nothing to draw: no work.
        coordinator.drawChips([])
        #expect(coordinator.chipRanges.isEmpty)
    }

    // MARK: The composer's keys

    final class KeyLog {
        var keys: [EditorCommand] = []
        var accepted: [Int] = []
    }

    func composer(text: String = "", picker: MentionPicker?, mentions: [Mention] = [], log: KeyLog) -> Composer {
        let actions = MentionActions(
            picker: picker, mentions: mentions, caretMoved: { _, _ in },
            key: { command in
                log.keys.append(command)
                return command == .down || command == .next
            },
            accept: { log.accepted.append($0) })
        return Composer(
            text: .constant(text), isFocused: .constant(true), agent: .claude, permissionMode: .rules, mentions: actions, onSend: {})
    }

    /// The picker sees each key first; what it leaves goes on to the `/` list and the mode key.
    @Test func thePickerSeesTheKeysFirst() {
        let log = KeyLog()
        let picker = MentionPickerTests.picker().typing("", newId: UUID()).0
        let view = composer(picker: picker, log: log)
        #expect(view.handleKey(.down))
        #expect(!view.handleKey(.up))
        #expect(view.acceptHighlighted())
        view.acceptMention(1)
        #expect(log.keys == [.down, .up, .next])
        #expect(log.accepted == [1])
        // → with the picker open is the key router's, which knows the caret; without a
        // router the arrow only moves the caret.
        #expect(!view.handleKey(.right))
        var routed = view
        routed.onKey = { command in
            log.keys.append(command)
            return true
        }
        #expect(routed.handleKey(.right))
        #expect(log.keys.last == .right)
        // No picker: Tab-or-→ is the `/` list's.
        let closed = composer(picker: nil, log: log)
        #expect(!closed.acceptHighlighted())
    }

    @Test func theDraftsMentionsAreChipRanges() {
        let log = KeyLog()
        let planner = Mention(kind: .agent, name: "planner", path: nil)
        let view = composer(text: "ask @planner", picker: nil, mentions: [planner], log: log)
        #expect(view.chipRanges == [NSRange(location: 4, length: 8)])
        #expect(composer(text: "ask @planner", picker: nil, log: log).chipRanges.isEmpty)
    }

    /// Each row says what it names; a kind the picker never lists reads neutrally.
    @Test func rowsSayWhatTheyName() {
        let rows: [(Mention, String, String)] = [
            (Mention(kind: .file, name: "a", path: "a.swift"), "doc", "File"),
            (Mention(kind: .file, name: "src", path: "src/"), "folder", "Folder"),
            (Mention(kind: .agent, name: "planner", path: nil), "person.crop.circle", "Agent"),
            (Mention(kind: .skill, name: "lint", path: nil), "sparkles", "Skill"),
            (Mention(kind: .image, name: "a.png", path: "a.png"), "at", "Mention"),
            (Mention(kind: .app, name: "drive", path: nil), "square.grid.2x2", "App"),
        ]
        for (mention, symbol, label) in rows {
            #expect(MentionRowView.symbol(for: mention) == symbol)
            #expect(MentionRowView.kindLabel(for: mention) == label)
        }
    }

    @Test func aClickedRowNamesItsIndex() {
        var picked: [Int] = []
        MentionRowView(mention: Mention(kind: .agent, name: "planner", path: nil), index: 2, isHighlighted: false) {
            picked.append($0)
        }.pick()
        #expect(picked == [2])
    }
}
