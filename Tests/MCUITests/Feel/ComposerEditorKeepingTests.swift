import AppKit
import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// The editor's side: the caret and selection go in when it appears and out as they move,
/// ↑ / ↓ at its edges recall prompts, and measuring a keystroke never re-wraps everything.
@MainActor
struct ComposerEditorKeepingTests {
    final class Reports {
        var text = ""
        var selections: [Range<Int>] = []
        var recalls: [PromptRecall] = []
        var recallAnswer = true
        var listTakesKeys = false
    }

    func coordinator(_ text: String, selection: Range<Int>? = nil, reports: Reports) -> ComposerEditorCoordinator {
        reports.text = text
        let editor = ComposerEditor(
            text: Binding(get: { reports.text }, set: { reports.text = $0 }), isFocused: .constant(false), onSubmit: {},
            onCommand: { _ in reports.listTakesKeys }, selection: selection,
            onSelection: { reports.selections.append($0) },
            onRecall: { step in
                reports.recalls.append(step)
                return reports.recallAnswer
            })
        return ComposerEditorCoordinator(parent: editor)
    }

    func press(_ selector: Selector, on coordinator: ComposerEditorCoordinator) -> Bool {
        coordinator.perform(selector, shift: false)
    }

    @Test func theDraftsSelectionIsRestoredWhenTheEditorAppears() {
        let reports = Reports()
        let coordinator = coordinator("half a thought", selection: 5..<9, reports: reports)
        #expect(coordinator.textView.selectedRange() == NSRange(location: 5, length: 4))
        // Restoring is not a move to report back.
        #expect(reports.selections.isEmpty)
        // Out of range: clamped to the text.
        let clamped = self.coordinator("short", selection: 3..<99, reports: Reports())
        #expect(clamped.textView.selectedRange() == NSRange(location: 3, length: 2))
        // None kept: the caret stays where AppKit puts it.
        #expect(self.coordinator("x", reports: Reports()).textView.string == "x")
    }

    @Test func everySelectionChangeIsReported() {
        let reports = Reports()
        let coordinator = coordinator("", reports: reports)
        coordinator.textView.insertText("hello", replacementRange: NSRange(location: 0, length: 0))
        #expect(reports.selections.last == 5..<5)
        coordinator.textView.setSelectedRange(NSRange(location: 1, length: 3))
        #expect(reports.selections.last == 1..<4)
        // The editor's own placement (a completion) is kept too.
        coordinator.place("/compact ")
        #expect(reports.selections.last == 9..<9)
    }

    @Test func upOnTheFirstLineAndDownOnTheLastRecall() {
        let reports = Reports()
        let coordinator = coordinator("one\ntwo", reports: reports)
        coordinator.textView.setSelectedRange(NSRange(location: 2, length: 0))
        #expect(press(#selector(NSResponder.moveUp(_:)), on: coordinator))
        // ↓ on the first of two lines moves the caret.
        #expect(!press(#selector(NSResponder.moveDown(_:)), on: coordinator))
        coordinator.textView.setSelectedRange(NSRange(location: 6, length: 0))
        #expect(!press(#selector(NSResponder.moveUp(_:)), on: coordinator))
        #expect(press(#selector(NSResponder.moveDown(_:)), on: coordinator))
        #expect(reports.recalls == [.previous, .next])
    }

    /// A recalled multi-line prompt: ↑ on its first line and ↓ on its last walk the
    /// history; its other lines move the caret.
    @Test func aRecalledMultiLinePromptRecallsOnlyAtItsEdges() {
        let reports = Reports()
        let coordinator = coordinator("one\ntwo\nthree", reports: reports)
        coordinator.textView.setSelectedRange(NSRange(location: 5, length: 0))
        #expect(!press(#selector(NSResponder.moveUp(_:)), on: coordinator))
        #expect(!press(#selector(NSResponder.moveDown(_:)), on: coordinator))
        coordinator.textView.setSelectedRange(NSRange(location: 1, length: 0))
        #expect(press(#selector(NSResponder.moveUp(_:)), on: coordinator))
        coordinator.textView.setSelectedRange(NSRange(location: 13, length: 0))
        #expect(press(#selector(NSResponder.moveDown(_:)), on: coordinator))
        #expect(reports.recalls == [.previous, .next])
    }

    @Test func anEmptyComposerRecallsBothWays() {
        let reports = Reports()
        let coordinator = coordinator("", reports: reports)
        #expect(press(#selector(NSResponder.moveUp(_:)), on: coordinator))
        #expect(press(#selector(NSResponder.moveDown(_:)), on: coordinator))
        #expect(reports.recalls == [.previous, .next])
    }

    /// A selection, a list that takes the arrows, or no prompt that way: the key is not a recall.
    @Test func arrowsAreRecallsOnlyWhenNothingElseWantsThem() {
        let reports = Reports()
        let coordinator = coordinator("one", reports: reports)
        coordinator.textView.setSelectedRange(NSRange(location: 0, length: 2))
        #expect(!press(#selector(NSResponder.moveUp(_:)), on: coordinator))
        coordinator.textView.setSelectedRange(NSRange(location: 1, length: 0))
        coordinator.textView.setMarkedText(
            "k", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(!press(#selector(NSResponder.moveUp(_:)), on: coordinator))
        coordinator.textView.unmarkText()
        reports.listTakesKeys = true
        #expect(press(#selector(NSResponder.moveUp(_:)), on: coordinator))
        reports.listTakesKeys = false
        reports.recallAnswer = false
        #expect(!press(#selector(NSResponder.moveUp(_:)), on: coordinator))
        #expect(reports.recalls == [.previous])
    }

    @Test func aWrappedLineIsALine() {
        let reports = Reports()
        let coordinator = coordinator(String(repeating: "word ", count: 40), reports: reports)
        coordinator.textView.setFrameSize(CGSize(width: 120, height: coordinator.textView.frame.height))
        coordinator.textView.setSelectedRange(NSRange(location: 199, length: 0))
        #expect(coordinator.textView.caretEdges()! == (first: false, last: true))
        coordinator.textView.setSelectedRange(NSRange(location: 1, length: 0))
        #expect(coordinator.textView.caretEdges()! == (first: true, last: false))
    }

    /// After a final line break the caret is on the empty last line.
    @Test func theLineAfterAFinalBreakIsTheLast() {
        let reports = Reports()
        let coordinator = coordinator("one\n", reports: reports)
        coordinator.textView.setSelectedRange(NSRange(location: 4, length: 0))
        #expect(coordinator.textView.caretEdges()! == (first: false, last: true))
        coordinator.textView.setSelectedRange(NSRange(location: 3, length: 0))
        #expect(coordinator.textView.caretEdges()! == (first: true, last: false))
    }

    /// Measuring after each key re-lays out only the edit: the whole text is wrapped again
    /// once per width, so a keystroke's cost does not grow with the draft.
    @Test func typingNeverRewrapsTheWholeDraft() {
        let reports = Reports()
        let coordinator = coordinator(String(repeating: "long draft ", count: 300), reports: reports)
        let textView = coordinator.textView
        let first = ComposerTextView.fit(textView, width: 400, lines: ComposerEditor.lines)
        #expect(textView.rewrapCount == 1)
        for character in "more words" {
            textView.insertText(String(character), replacementRange: textView.selectedRange())
            _ = ComposerTextView.fit(textView, width: 400, lines: ComposerEditor.lines)
        }
        #expect(textView.rewrapCount == 1)
        #expect(first == ComposerTextView.fittingHeight(of: textView, width: 400, lines: ComposerEditor.lines))
        // A new width wraps everything again, once.
        _ = ComposerTextView.fit(textView, width: 300, lines: ComposerEditor.lines)
        _ = ComposerTextView.fit(textView, width: 300, lines: ComposerEditor.lines)
        #expect(textView.rewrapCount == 2)
        // The width the scroll view gives the view itself is not a reason (FEEL2): measuring
        // and laying out at two widths in turn wrapped the whole draft on every pass.
        textView.setFrameSize(CGSize(width: 250, height: textView.frame.height))
        _ = ComposerTextView.fit(textView, width: 300, lines: ComposerEditor.lines)
        #expect(textView.rewrapCount == 2)
    }

    /// FEEL2: SwiftUI measures the editor at widths it never places it at (the window's
    /// minimum size, a list beside it). Measuring leaves the views as they are: the text view
    /// keeps its frame and its wrapping, and nothing is marked for another layout pass, so
    /// a pass never makes the next one.
    @Test func measuringNeverTouchesTheViews() {
        let reports = Reports()
        let coordinator = coordinator(String(repeating: "word ", count: 60), reports: reports)
        let textView = coordinator.textView
        let scroll = ComposerTextView.scrollView(around: textView)
        scroll.frame = CGRect(x: 0, y: 0, width: 612, height: 120)
        scroll.layoutSubtreeIfNeeded()
        let frame = textView.frame
        let lines = textView.layoutManager!.usedRect(for: textView.textContainer!)
        for width in [612.33, 1, 300, 900.5] {
            _ = ComposerTextView.fit(textView, width: width, lines: ComposerEditor.lines)
            #expect(textView.frame == frame)
            #expect(!scroll.needsLayout)
            #expect(textView.layoutManager!.usedRect(for: textView.textContainer!) == lines)
        }
        // What it measured at the view's own width is what the view shows.
        let line = textView.layoutManager!.defaultLineHeight(for: textView.font!)
        let measured = ComposerTextView.fit(textView, width: frame.width, lines: 1...100)
        #expect(abs(measured - max(lines.height, line).rounded(.up)) < 1)
    }

    @Test func draftKeepingActsOnItsOwnSession() {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        let id = ComposerIsolationTests.working
        model.setDraft(Draft(text: "abc", selection: 1..<2, mentions: []), for: id)
        let keeping = DraftKeeping(model: model, sessionId: id)
        #expect(keeping.selection == 1..<2)
        keeping.selectionMoved(3..<3)
        #expect(model.storedSelection(for: id) == 3..<3)
        #expect(!keeping.recall(.previous))
    }

    @Test func pendingChipsAreDrawnOnTheirEchoes() {
        let echoed = PendingChip(
            input: SentInput(id: Fixtures.id(1), text: "a", sentAt: Fixtures.now), phase: .fresh, offersSendAgain: false)
        let loose = PendingChip(
            input: SentInput(id: Fixtures.id(2), text: "b", sentAt: Fixtures.now), phase: .fresh, offersSendAgain: false)
        let rows: [TimelineRow] = [
            .assistant(id: "a1", at: Fixtures.now, text: "hi"),
            .user(id: echoed.input.itemId, at: Fixtures.now, text: "a"),
        ]
        let local: Set<String> = [echoed.input.itemId]
        #expect(ConversationList.echoChip(of: rows[1], in: [echoed, loose], localIds: local) == echoed)
        #expect(ConversationList.echoChip(of: rows[0], in: [echoed], localIds: local) == nil)
        // A row the host sent is never drawn as a chip, even under the same id.
        #expect(ConversationList.echoChip(of: rows[1], in: [echoed], localIds: []) == nil)
        #expect(ConversationList.unechoed([echoed, loose], localIds: local) == [loose])
        // An echo offers no rewind or fork; a host row does.
        let actions = UserRowActions(rewindFiles: { _ in }, fork: { _ in }, rewindConversation: { _ in })
        let list = ConversationList(
            rows: rows, hasEarlier: false, follow: .following, localIds: local, userRowActions: actions, onShowEarlier: {})
        #expect(list.row(rows[1]).userRowActions == nil)
        #expect(list.row(rows[0]).userRowActions != nil)
    }
}
