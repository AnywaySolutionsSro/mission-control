import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// The Review sheet's model: requests, answers, navigation, keyboard, ask and the viewer.
@MainActor
struct ReviewModelTests {
    let sent = SentMessages()

    var review: ReviewModel {
        get throws { try #require(model.review) }
    }

    let model: AppModel

    init() {
        model = ReviewFixtures.openModel(sent: sent)
    }

    @Test func openingAsksForTheListAndTheFirstDiff() throws {
        #expect(sent.all == [
            .listChanges(sessionId: ReviewFixtures.session, base: .head),
            .fileDiff(sessionId: ReviewFixtures.session, path: ReviewFixtures.files[0].path, base: .head),
        ])
        let review = try review
        #expect(!review.sessionName.isEmpty)
        #expect(review.rows.count == ReviewFixtures.files.count)
        #expect(review.selectedPath == ReviewFixtures.files[0].path)
        #expect(review.diff == ReviewFixtures.diff())
        #expect(review.countText == "6 files")
        #expect(model.changeCounts[ReviewFixtures.session] == 6)
        #expect(model.reviewButtonTitle(sessionId: ReviewFixtures.session) == "Review changes (6)")
        #expect(model.reviewButtonTitle(sessionId: "s-7f3a") == "Review changes")
    }

    @Test func unknownSessionsDoNotOpen() {
        let model = Models.typical()
        model.openReview(sessionId: "nope")
        #expect(model.review == nil)
        var sent: [ClientMessage] = []
        model.onSend = { sent.append($0) }
        model.refreshChangeCount(sessionId: "nope")
        model.refreshChangeCount(sessionId: "s-7f3a")
        #expect(sent == [.listChanges(sessionId: "s-7f3a", base: .head)])
    }

    @Test func rowsAreRevealedAndFiltered() throws {
        let review = try review
        let hostile = review.rows[5]
        #expect(hostile.id == ReviewFixtures.files[5].path)
        #expect(!hostile.path.contains("\n") && !hostile.path.contains("\u{1B}"))
        #expect(review.rows[1].oldPath == "docs/pairing-old.md")
        #expect(review.rows[2].note == "binary")
        #expect(review.rows[3].note == "too large")
        #expect(review.rows[0].name == "PairingGuide.swift")
        #expect(review.rows[0].directory == "Sources/Pairing/")
        review.filter = "PAIRING"
        #expect(review.rows.map(\.id) == [ReviewFixtures.files[0].path, ReviewFixtures.files[1].path])
        review.filter = "old"
        #expect(review.rows.map(\.id) == [ReviewFixtures.files[1].path, ReviewFixtures.files[4].path])
        review.filter = "  "
        #expect(review.rows.count == 6)
        review.filter = "zzz"
        #expect(review.rows.isEmpty)
        // The selection survives a filter that hides it.
        #expect(review.selectedRow?.id == ReviewFixtures.files[0].path)
    }

    @Test func staleAnswersAreIgnored() throws {
        let review = try review
        model.apply(.fileDiff(ReviewFixtures.diff("other")))
        model.apply(.fileDiff(ReviewFixtures.diff(base: .upstream)))
        model.apply(.fileDiff(FileDiff(sessionId: "s-x", path: ReviewFixtures.files[0].path, base: .head, hunks: [])))
        #expect(review.diff == ReviewFixtures.diff())
        model.apply(.changes(ChangeList(sessionId: "s-x", base: .head, baseCommit: nil, files: [], totalFiles: 0)))
        model.apply(.changes(ReviewFixtures.list(base: .upstream, files: [])))
        #expect(review.rows.count == 6)
        // Counts are kept for other sessions' HEAD lists only.
        #expect(model.changeCounts["s-x"] == 0)
        model.apply(.changes(ChangeList(sessionId: "s-y", base: .head, baseCommit: nil, files: [], totalFiles: 0, error: "x")))
        #expect(model.changeCounts["s-y"] == nil)
    }

    @Test func choosingABaseStartsOver() throws {
        let review = try review
        review.choose(base: .head)
        review.choose(base: .sessionStart)
        #expect(review.list == nil && review.rows.isEmpty && review.selectedPath == nil && review.diff == nil)
        #expect(review.isLoading)
        #expect(sent.all.last == .listChanges(sessionId: ReviewFixtures.session, base: .sessionStart))
        model.apply(.changes(ReviewFixtures.list(base: .sessionStart, files: [], error: "the session's start commit is unknown")))
        #expect(!review.isLoading)
        #expect(review.selectedPath == nil)
        #expect(review.countText == "0 files")
    }

    @Test func aRefreshKeepsTheSelectionWhenTheFileIsStillThere() throws {
        let review = try review
        review.select(path: ReviewFixtures.files[1].path)
        review.refresh()
        model.apply(.changes(ReviewFixtures.list()))
        #expect(review.selectedPath == ReviewFixtures.files[1].path)
        #expect(sent.all.suffix(2) == [
            .listChanges(sessionId: ReviewFixtures.session, base: .head),
            .fileDiff(sessionId: ReviewFixtures.session, path: ReviewFixtures.files[1].path, base: .head),
        ])
        // Gone from the list: the first file is selected instead.
        model.apply(.changes(ReviewFixtures.list(files: [ReviewFixtures.files[4]], total: 900)))
        #expect(review.selectedPath == ReviewFixtures.files[4].path)
        #expect(review.countText == "1 of 900 files")
        model.apply(.changes(ReviewFixtures.list(files: [ReviewFixtures.files[4]], total: 1)))
        #expect(review.countText == "1 file")
        // Selecting the shown file again asks nothing.
        let count = sent.all.count
        model.apply(.fileDiff(ReviewFixtures.diff(ReviewFixtures.files[4].path)))
        review.select(path: ReviewFixtures.files[4].path)
        #expect(sent.all.count == count)
    }

    @Test func diffRowsNumberLinesAndShowGaps() throws {
        let review = try review
        let rows = review.diffRows
        #expect(rows.first == .gap(before: 0, count: 11))
        #expect(rows[1] == .hunk(index: 0, header: "@@ -12,6 +12,7 @@ struct PairingGuide {", collapsed: false))
        #expect(rows[2] == .line(id: 0, kind: .context, old: 12, new: 12, text: "    let steps: [Step]"))
        #expect(rows[4] == .line(id: 2, kind: .removed, old: 14, new: nil, text: "    func render() -> String {"))
        #expect(rows[5] == .line(id: 3, kind: .added, old: nil, new: 14, text: "    func render(for host: Host) -> String {"))
        #expect(rows[10] == .gap(before: 1, count: 62))
        #expect(rows.last == .line(id: 11, kind: .noNewline, old: nil, new: nil, text: " No newline at end of file"))
        #expect(Set(rows.map(\.id)).count == rows.count)

        review.toggleHunk(0)
        #expect(review.diffRows.count == rows.count - 8)
        #expect(review.diffRows[1] == .hunk(index: 0, header: rows[1].hunkHeader, collapsed: true))
        review.toggleHunk(0)
        #expect(review.diffRows == rows)
    }

    @Test func hunkAndFileNavigation() throws {
        let review = try review
        review.moveHunk(by: 1)
        #expect(review.currentHunk == 1)
        #expect(review.scrollTarget == "hunk-1")
        review.moveHunk(by: 1)
        #expect(review.currentHunk == 1)
        review.moveHunk(by: -5)
        #expect(review.currentHunk == 0)

        review.moveFile(by: 1)
        #expect(review.selectedPath == ReviewFixtures.files[1].path)
        #expect(review.diff == nil && review.scrollTarget == nil)
        review.moveHunk(by: 1)
        #expect(review.currentHunk == 0)
        review.moveFile(by: -1)
        review.moveFile(by: -1)
        #expect(review.selectedPath == ReviewFixtures.files[0].path)
        review.filter = "Tests"
        review.moveFile(by: 1)
        #expect(review.selectedPath == ReviewFixtures.files[4].path)
        review.filter = "PairingGuide"
        review.moveFile(by: -1)
        #expect(review.selectedPath == ReviewFixtures.files[0].path)
        review.filter = "zzz"
        review.moveFile(by: 1)
        #expect(review.selectedPath == ReviewFixtures.files[0].path)
    }

    @Test func movingFromNoSelectionStartsAtAnEnd() throws {
        let review = try review
        review.filter = "Tests"
        review.selectedPath = nil
        review.moveFile(by: -1)
        #expect(review.selectedPath == ReviewFixtures.files[4].path)
        review.selectedPath = nil
        review.moveFile(by: 1)
        #expect(review.selectedPath == ReviewFixtures.files[4].path)
    }

    @Test func diffAnswersClampTheCurrentHunk() throws {
        let review = try review
        review.moveHunk(by: 1)
        model.apply(.fileDiff(ReviewFixtures.diff(hunks: [ReviewFixtures.hunks[0]])))
        #expect(review.currentHunk == 0)
        model.apply(.fileDiff(ReviewFixtures.diff(hunks: [])))
        #expect(review.currentHunk == 0)
    }

    // MARK: Keyboard

    @Test func reviewKeyMap() {
        let keys: [(Character, EventModifiers, ReviewIntent?)] = [
            ("j", [], .nextFile), ("k", [], .previousFile), ("n", [], .nextHunk), ("p", [], .previousHunk),
            ("f", .command, .find), (KeyEquivalent.escape.character, [], .close), ("j", .command, nil), ("x", [], nil),
        ]
        for (key, modifiers, intent) in keys {
            #expect(ReviewKeyMap.intent(for: KeyInput(key: key, modifiers: modifiers)) == intent)
        }
    }

    @Test func keysMoveCloseAndFind() throws {
        let review = try review
        var closed = 0
        func press(_ key: Character, _ modifiers: EventModifiers = []) -> Bool {
            review.handle(KeyInput(key: key, modifiers: modifiers)) { closed += 1 }
        }
        #expect(press("n"))
        #expect(review.currentHunk == 1)
        #expect(press("p"))
        #expect(review.currentHunk == 0)
        #expect(press("j"))
        #expect(review.selectedPath == ReviewFixtures.files[1].path)
        #expect(press("k"))
        #expect(review.selectedPath == ReviewFixtures.files[0].path)
        #expect(!press("f", .command))
        #expect(!press("x"))

        review.setEditing(true)
        #expect(!press("j"))
        review.setEditing(false)

        review.openFile()
        let viewer = try #require(review.viewer)
        #expect(!press("j"))
        #expect(press("f", .command))
        #expect(viewer.isSearching)
        review.setEditing(true)
        #expect(press("f", .command))
        #expect(press(KeyEquivalent.escape.character))
        #expect(!viewer.isSearching)
        review.beginAsk()
        #expect(press(KeyEquivalent.escape.character))
        #expect(review.askDraft == nil)
        #expect(press(KeyEquivalent.escape.character))
        #expect(review.viewer == nil)
        #expect(closed == 0)
        #expect(press(KeyEquivalent.escape.character))
        #expect(closed == 1)
    }

    @Test func filteringBeforeAListAndOddNames() {
        let fresh = ReviewModel(sessionId: ReviewFixtures.session, sessionName: "n", send: { _ in })
        fresh.filter = "x"
        #expect(fresh.rows.isEmpty && fresh.countText == "")
        #expect(ReviewFileRow(ChangedFile(path: "/", status: .modified)).name == "/")
        #expect(ReviewFileRow(ChangedFile(path: "a/b", status: .modified)).name == "b")
    }

    @Test func windowKeysPauseWhileTheReviewIsOpen() {
        let pending = model.pending.count
        model.show(.inbox)
        #expect(!model.handle(KeyInput(key: "y", modifiers: [])))
        #expect(model.pending.count == pending)
        model.closeReview()
        #expect(model.handle(KeyInput(key: "j", modifiers: [])))
    }

    // MARK: Ask

    @Test func askReferencesTheFileOrHunk() throws {
        let review = try review
        review.beginAsk()
        #expect(review.askDraft == "In `Sources/Pairing/PairingGuide.swift`, lines 12–18 (@@ -12,6 +12,7 @@ struct PairingGuide {): ")
        review.cancelAsk()
        #expect(review.askDraft == nil)
        model.apply(.fileDiff(ReviewFixtures.diff(hunks: [DiffHunk(oldStart: 3, oldCount: 1, newStart: 3, newCount: 0, section: "", lines: [])])))
        #expect(review.reference == "In `Sources/Pairing/PairingGuide.swift`, lines 3–3 (@@ -3,1 +3,0 @@): ")
        review.select(path: ReviewFixtures.files[5].path)
        #expect(review.reference == "In `notes/new line.txt`: ")
        review.selectedPath = nil
        #expect(review.reference == nil)
    }

    @Test func sendingTheAskMessagesTheSessionAndCloses() throws {
        let review = try review
        model.sendReviewAsk()
        #expect(model.review != nil)
        review.askDraft = "   "
        model.sendReviewAsk()
        #expect(model.review != nil)
        review.askDraft = "In `x`: rename this"
        model.sendReviewAsk()
        #expect(sent.all.last?.withoutClientId == .sendText(sessionId: ReviewFixtures.session, text: "In `x`: rename this"))
        #expect(model.review == nil)
        #expect(model.toast?.message.hasPrefix("Sent to ") == true)
        model.closeReview()
        model.sendReviewAsk()
    }

    @Test func answersWithoutAReviewAreHarmless() {
        let model = Models.typical()
        model.apply(.changes(ReviewFixtures.list()))
        model.apply(.fileDiff(ReviewFixtures.diff()))
        model.apply(.fileChunk(ReviewFixtures.chunk("a", lines: ["x"])))
        model.applyReview(.projects([]))
        #expect(model.changeCounts[ReviewFixtures.session] == 6)
    }

    // MARK: File viewer

    @Test func viewerFetchesChunksInOrder() throws {
        let review = try review
        review.openFile()
        let viewer = try #require(review.viewer)
        let path = ReviewFixtures.files[0].path
        #expect(sent.all.last == .readFile(sessionId: ReviewFixtures.session, path: path, startLine: 1))
        #expect(viewer.isLoading && !viewer.isMarkdown)
        model.apply(.fileChunk(ReviewFixtures.chunk(path, start: 2, lines: ["stale"])))
        model.apply(.fileChunk(ReviewFixtures.chunk("other", lines: ["other"])))
        #expect(viewer.lines.isEmpty)
        model.apply(.fileChunk(ReviewFixtures.chunk(path, lines: ["a", "b"], total: 3)))
        #expect(sent.all.last == .readFile(sessionId: ReviewFixtures.session, path: path, startLine: 3))
        #expect(viewer.isLoading)
        model.apply(.fileChunk(ReviewFixtures.chunk(path, start: 3, lines: ["c", "extra"], total: 3, size: 6)))
        #expect(viewer.lines == ["a", "b", "c"])
        #expect(!viewer.isLoading)
        #expect(viewer.summary == "3 lines · 6 bytes")
        // A chunk that brings nothing ends the loading.
        let empty = FileViewerModel(sessionId: ReviewFixtures.session, path: "e", send: { _ in })
        empty.apply(ReviewFixtures.chunk("e", lines: [], total: 5))
        #expect(!empty.isLoading)
        empty.apply(ReviewFixtures.chunk("e", lines: [], total: 1, size: 0))
        #expect(empty.summary == "1 line · Zero KB")
    }

    @Test func refusedFilesSayWhy() {
        let viewer = FileViewerModel(sessionId: ReviewFixtures.session, path: "b.bin", send: { _ in })
        viewer.apply(ReviewFixtures.chunk("b.bin", lines: [], size: 2_048, refusal: "binary file"))
        #expect(viewer.refusal == "Binary file (2 KB).")
        #expect(FileViewerModel.describe("sensitive file", byteSize: 0) == "Sensitive file.")
        #expect(!viewer.isLoading)
    }

    @Test func searchFindsAndSteps() {
        let viewer = FileViewerModel(sessionId: ReviewFixtures.session, path: "README.MD", send: { _ in })
        #expect(viewer.isMarkdown)
        viewer.apply(ReviewFixtures.chunk("README.MD", lines: ["Alpha", "beta", "ALPHA beta", "gamma"]))
        #expect(viewer.matchText == "")
        viewer.beginSearch()
        viewer.query = "alpha"
        #expect(viewer.matches == [0, 2])
        #expect(viewer.matchText == "1 of 2")
        #expect(viewer.scrollTarget == 0)
        viewer.moveMatch(by: 1)
        #expect(viewer.currentMatchLine == 2 && viewer.scrollTarget == 2)
        viewer.moveMatch(by: 1)
        #expect(viewer.currentMatchLine == 0)
        viewer.moveMatch(by: -1)
        #expect(viewer.currentMatchLine == 2)
        // Narrowing keeps the current match when it still matches.
        viewer.query = "alpha beta"
        #expect(viewer.matches == [2] && viewer.currentMatchLine == 2)
        viewer.query = "nothing"
        #expect(viewer.matchText == "No matches")
        viewer.moveMatch(by: 1)
        #expect(viewer.currentMatchLine == nil)
        viewer.endSearch()
        #expect(!viewer.isSearching && viewer.query.isEmpty && viewer.matches.isEmpty)
        #expect(FileViewerModel(sessionId: "s", path: "x.markdown", send: { _ in }).isMarkdown)
    }

    @Test func openFileNeedsASelection() throws {
        let review = try review
        review.selectedPath = nil
        review.openFile()
        #expect(review.viewer == nil)
        review.selectedPath = ReviewFixtures.files[0].path
        review.openFile()
        review.closeFile()
        #expect(review.viewer == nil)
    }

    @Test func notes() {
        #expect(ReviewDiffNote.text(ReviewFixtures.diff(refusal: "sensitive file"), status: .modified) == "Sensitive file.")
        #expect(ReviewDiffNote.text(ReviewFixtures.diff(binary: true), status: .modified) == "Binary file — not shown as text.")
        #expect(ReviewDiffNote.text(ReviewFixtures.diff(tooLarge: true), status: .added)?.hasPrefix("Too large") == true)
        #expect(ReviewDiffNote.text(ReviewFixtures.diff(hunks: []), status: .deleted) == "The file was deleted and was empty.")
        #expect(ReviewDiffNote.text(ReviewFixtures.diff(hunks: []), status: nil) == "No changes to show.")
        #expect(ReviewDiffNote.text(ReviewFixtures.diff(), status: .modified) == nil)
        #expect("".capitalizedFirst == "")
    }
}

extension ReviewDiffRow {
    var hunkHeader: String {
        if case .hunk(_, let header, _) = self { return header }
        return ""
    }
}
