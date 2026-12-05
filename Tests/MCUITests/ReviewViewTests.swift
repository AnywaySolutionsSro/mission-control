import AppKit
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// The Review views' actions and helpers, called directly, and the safe Markdown renderer.
@MainActor
struct ReviewViewTests {
    let sent = SentMessages()
    let model: AppModel

    init() {
        model = ReviewFixtures.openModel(sent: sent)
    }

    var review: ReviewModel { model.review! }

    @Test func reviewViewKeysAndClose() {
        let view = ReviewView(model: model, review: review)
        view.focusKeyboard()
        #expect(view.handle(FakeKeyPress(key: "n", modifiers: [])) == .handled)
        #expect(review.currentHunk == 1)
        #expect(view.handle(FakeKeyPress(key: "x", modifiers: [])) == .ignored)
        #expect(view.handle(FakeKeyPress(key: .escape, modifiers: [])) == .handled)
        #expect(model.review == nil)
    }

    @Test func theDiffPaneSaysWhatTheHostLeftOut() {
        #expect(ReviewDiffPane.notice(review) == nil)
        model.apply(.fileDiff(ReviewFixtures.diff(note: "Changes to other\u{202E} files\nare not shown.")))
        // The host's sentence, drawn as inert text on one line.
        let notice = ReviewDiffPane.notice(review)
        #expect(notice?.contains("\u{202E}") == false && notice?.contains("\n") == false)
        #expect(notice?.hasPrefix("Changes to other") == true)
        // It stands beside the diff, not in its place.
        #expect(ReviewDiffPane.note(review) == nil)
        model.apply(.fileDiff(ReviewFixtures.diff(hunks: [], note: "Left out.")))
        #expect(ReviewDiffPane.notice(review) == "Left out." && ReviewDiffPane.note(review) == "No changes to show.")
        // Another file's diff starts without it.
        review.select(path: ReviewFixtures.files[1].path)
        #expect(ReviewDiffPane.notice(review) == nil)
    }

    @Test func headerBaseAndSubtitle() {
        let header = ReviewHeader(review: review, onClose: {})
        #expect(header.getBase() == .head)
        #expect(header.baseBinding.wrappedValue == .head)
        header.baseBinding.wrappedValue = .upstream
        #expect(review.base == .upstream)
        #expect(ReviewBase.allCases.map(ReviewHeader.title) == ["HEAD", "Session start", "Upstream"])
        #expect(ReviewHeader.subtitle(review) == review.sessionName)
        model.apply(.changes(ReviewFixtures.list(base: .upstream)))
        #expect(ReviewHeader.subtitle(review) == review.sessionName + " · 6 files · vs Upstream (1a2b3c4d5e6f)")
    }

    @Test func askBar() {
        review.beginAsk()
        let bar = ReviewAskBar(model: model, review: review)
        bar.focus()
        bar.reportFocus()
        #expect(!review.isEditing)
        #expect(bar.currentDraft().hasPrefix("In `"))
        bar.setDraft("Rename it")
        #expect(bar.draft.wrappedValue == "Rename it")
        bar.draft.wrappedValue = "Rename this"
        bar.send()
        #expect(sent.all.last?.withoutClientId == .sendText(sessionId: ReviewFixtures.session, text: "Rename this"))
        #expect(model.review == nil)
        #expect(ReviewAskBar(model: model, review: ReviewModel(sessionId: "s", sessionName: "n", send: { _ in })).currentDraft() == "")
    }

    @Test func fileListPieces() {
        ReviewFilterField(review: review).reportFocus()
        let rows = review.rows
        ReviewFileRowView(review: review, row: rows[1], isSelected: false).select()
        #expect(review.selectedPath == rows[1].id)
        #expect(ReviewFileRowView.location(rows[0]) == "Sources/Pairing/")
        #expect(ReviewFileRowView.location(rows[1]) == "from docs/pairing-old.md")
        let top = ReviewFileRow(ChangedFile(path: "README.md", status: .modified, added: 1, removed: nil))
        #expect(ReviewFileRowView.location(top) == ".")
        #expect(ReviewFileRowView.accessibility(rows[0]) == "Modified, Sources/Pairing/PairingGuide.swift, 14 added, 6 removed")
        #expect(ReviewFileRowView.accessibility(rows[2]) == "Modified, Assets/logo.png, binary")
        #expect(ReviewCounts.text(ReviewFileRow(ChangedFile(path: "u", status: .untracked))) == "")
        #expect(ReviewFileRowView.accessibility(ReviewFileRow(ChangedFile(path: "u", status: .untracked))) == "Untracked, u")
        let statuses: [ChangeStatus] = [.added, .modified, .deleted, .renamed, .copied, .typeChanged, .unmerged, .untracked, .unknown]
        #expect(Set(statuses.map(ReviewStatusBadge.word)).count == statuses.count)
        for status in statuses { _ = ReviewStatusBadge.tone(status) }
    }

    @Test func fileListPlaceholders() {
        let fresh = ReviewModel(sessionId: ReviewFixtures.session, sessionName: "n", send: { _ in })
        #expect(ReviewFileList.placeholder(fresh) == "Loading changes…")
        fresh.isLoading = false
        #expect(ReviewFileList.placeholder(fresh) == "No changes loaded.")
        fresh.apply(ReviewFixtures.list(error: "no upstream"))
        #expect(ReviewFileList.placeholder(fresh) == "No upstream.")
        fresh.apply(ReviewFixtures.list(files: []))
        #expect(ReviewFileList.placeholder(fresh) == "No changes against HEAD.")
        #expect(ReviewDiffPane.note(fresh) == "")
        fresh.apply(ReviewFixtures.list())
        #expect(ReviewFileList.placeholder(fresh) == nil)
        #expect(ReviewDiffPane.note(fresh) == "Loading diff…")
        fresh.filter = "zzz"
        #expect(ReviewFileList.placeholder(fresh) == "No files match the filter.")
        fresh.selectedPath = nil
        fresh.filter = ""
        #expect(ReviewDiffPane.note(fresh) == "Select a file.")
        #expect(ReviewDiffPane.note(review) == nil)
    }

    @Test func diffPieces() {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("mc-review-\(UUID().uuidString)"))
        let row = review.rows[5]
        ReviewDiffHeader(review: review, row: row, pasteboard: pasteboard).copyPath()
        #expect(pasteboard.string(forType: .string) == ReviewFixtures.files[5].path)
        #expect(ReviewDiffHeader.title(review.rows[1]) == "docs/pairing-old.md → docs/pairing.md")
        #expect(ReviewDiffHeader.title(review.rows[0]) == review.rows[0].path)
        #expect(ReviewDiffRowView.gapText(1) == "⋯ 1 unchanged line")
        #expect(ReviewDiffRowView.gapText(4) == "⋯ 4 unchanged lines")
        ReviewHunkHeader(review: review, index: 1, header: "@@", collapsed: false, isCurrent: false).toggle()
        #expect(review.collapsedHunks == [1])
        #expect(ReviewDiffLineView.number(nil) == "" && ReviewDiffLineView.number(7) == "7")
        let kinds: [DiffHunkLine.Kind] = [.context, .added, .removed, .noNewline]
        #expect(kinds.map(ReviewDiffLineView.marker) == ["", "+", "−", ""])
        #expect(kinds.map(ReviewDiffLineView.style) == [.context, .added, .removed, .context])
        #expect(ReviewDiffLineView.ink(.noNewline) == Palette.textTertiary)
        #expect(ReviewDiffLineView.ink(.added) == Palette.textPrimary)
    }

    @Test func viewerPieces() {
        review.openFile()
        let viewer = review.viewer!
        viewer.apply(ReviewFixtures.chunk(viewer.path, lines: ["alpha", "beta", "alpha"]))
        viewer.query = "alpha"
        #expect(FileViewerPane.match(viewer, 0) == .current)
        #expect(FileViewerPane.match(viewer, 2) == .other)
        #expect(FileViewerPane.match(viewer, 1) == FileLineView.Match.none)
        #expect(FileLineView.fill(.none) == .clear)
        #expect(FileLineView.fill(.other) == Palette.warningSoft)
        #expect(FileLineView.fill(.current) == Palette.warningGlow)
        let bar = FileSearchBar(viewer: viewer)
        bar.focus()
        bar.next()
        #expect(viewer.currentMatchLine == 2)
        bar.previous()
        #expect(viewer.currentMatchLine == 0)
        #expect([1, 2, 3, 4].map(ReviewMarkdownBlockView.headingFont) == [Typography.headline, Typography.title, Typography.bodyEmphasis, Typography.bodyEmphasis])
    }

    @Test func theHeaderButtonOpensTheReviewAndRefreshesItsCount() {
        let model = Models.typical()
        model.onSend = { self.sent.record($0) }
        let button = ReviewChangesButton(model: model, sessionId: ReviewFixtures.session)
        button.refreshChangeCount()
        #expect(sent.all.last == .listChanges(sessionId: ReviewFixtures.session, base: .head))
        button.openReview()
        #expect(model.review?.sessionId == ReviewFixtures.session)
    }

    // MARK: Markdown

    @Test func markdownBlocks() {
        let lines = [
            "# Title", "", "Some *emphasis* and `code`", "continued [link](https://evil.example)", "",
            "- one", "* two", "1. first", "2. second", "> quoted", "> more", "---", "```swift", "let x = 1", "```",
            "####### not a heading", "-not a bullet", "12x. not numbered", "```", "unterminated",
        ]
        let blocks = ReviewMarkdown.blocks(lines)
        #expect(blocks.count == 9)
        guard case .heading(1, let title) = blocks[0] else { Issue.record("heading"); return }
        #expect(String(title.characters) == "Title")
        guard case .paragraph(let paragraph) = blocks[1] else { Issue.record("paragraph"); return }
        #expect(String(paragraph.characters) == "Some emphasis and code continued link")
        #expect(paragraph.runs.allSatisfy { $0.link == nil })
        guard case .bulletList(let bullets) = blocks[2] else { Issue.record("bullets"); return }
        #expect(bullets.count == 2)
        guard case .numberedList(1, let items) = blocks[3] else { Issue.record("numbered"); return }
        #expect(items.count == 2)
        guard case .quote(let quote) = blocks[4] else { Issue.record("quote"); return }
        #expect(String(quote.characters) == "quoted more")
        #expect(blocks[5] == .rule)
        #expect(blocks[6] == .code(language: "swift", text: "let x = 1"))
        guard case .paragraph(let tail) = blocks[7] else { Issue.record("tail"); return }
        #expect(String(tail.characters) == "####### not a heading -not a bullet 12x. not numbered")
        #expect(blocks[8] == .code(language: nil, text: "unterminated"))
    }

    @Test func markdownImagesLoseTheirSourceAndFailuresStayPlain() {
        let image = ReviewMarkdown.inline("![logo](https://evil.example/x.png)")
        #expect(image.runs.allSatisfy { $0.imageURL == nil && $0.link == nil })
        struct Failure: Error {}
        let plain = ReviewMarkdown.inline("*x*") { _ in throw Failure() }
        #expect(String(plain.characters) == "*x*")
    }
}
