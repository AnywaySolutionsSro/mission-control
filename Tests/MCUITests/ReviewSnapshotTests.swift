import AppKit
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// The Review pane in dark and light: list and diff, a large file, a binary file, no
/// changes, an error, the file viewer (text with search, rendered Markdown) and the ask bar.
@MainActor
struct ReviewSnapshotTests {
    static let size = CGSize(width: 1180, height: 720)

    func pane(_ model: AppModel) -> some View {
        Canvas { ReviewView(model: model, review: model.review!) }
    }

    @Test func listAndDiff() {
        assertAppearances(of: pane(ReviewFixtures.openModel()), size: Self.size, named: "review-diff")
    }

    @Test func aDiffThatLeavesOtherFilesOut() {
        let model = ReviewFixtures.openModel()
        model.apply(.fileDiff(ReviewFixtures.diff(note: "Changes to other files under this path are not shown.")))
        assertAppearances(of: pane(model), size: Self.size, named: "review-diff-note")
    }

    @Test func unwrappedWithAFoldedHunkAndTheSecondCurrent() {
        let model = ReviewFixtures.openModel()
        model.review!.wrapsLines = false
        model.review!.moveHunk(by: 1)
        model.review!.toggleHunk(0)
        assertAppearances(of: pane(model), size: Self.size, named: "review-unwrapped")
    }

    @Test func largeFileAndACutList() {
        let model = ReviewFixtures.openModel()
        model.apply(.changes(ReviewFixtures.list(total: 812)))
        let review = model.review!
        review.select(path: ReviewFixtures.files[3].path)
        model.apply(.fileDiff(ReviewFixtures.diff(ReviewFixtures.files[3].path, hunks: [], tooLarge: true)))
        assertAppearances(of: pane(model), size: Self.size, named: "review-large")
    }

    @Test func binaryFile() {
        let model = ReviewFixtures.openModel()
        model.review!.select(path: ReviewFixtures.files[2].path)
        model.apply(.fileDiff(ReviewFixtures.diff(ReviewFixtures.files[2].path, hunks: [], binary: true)))
        assertAppearances(of: pane(model), size: Self.size, named: "review-binary")
    }

    @Test func noChangesAndLoading() {
        let model = Models.typical()
        model.openReview(sessionId: ReviewFixtures.session)
        assertAppearances(of: pane(model), size: Self.size, named: "review-loading")
        model.apply(.changes(ReviewFixtures.list(files: [])))
        assertAppearances(of: pane(model), size: Self.size, named: "review-empty")
    }

    @Test func anError() {
        let model = Models.typical()
        model.openReview(sessionId: ReviewFixtures.session)
        model.review!.choose(base: .upstream)
        model.apply(.changes(ReviewFixtures.list(base: .upstream, files: [], error: "the branch has no upstream")))
        assertAppearances(of: pane(model), size: Self.size, named: "review-error")
    }

    @Test func fileViewerWithSearch() {
        let model = ReviewFixtures.openModel()
        let review = model.review!
        review.openFile()
        let viewer = review.viewer!
        let lines = (1...40).map { "line \($0): " + ($0 % 7 == 0 ? "pairing step" : "plain text") }
        viewer.apply(ReviewFixtures.chunk(viewer.path, lines: lines, size: 900))
        viewer.beginSearch()
        viewer.query = "pairing"
        assertAppearances(of: pane(model), size: Self.size, named: "review-viewer")
    }

    @Test func fileViewerStates() {
        let model = ReviewFixtures.openModel()
        let review = model.review!
        review.openFile()
        assertAppearances(of: pane(model), size: Self.size, named: "review-viewer-loading")
        review.viewer!.apply(ReviewFixtures.chunk(review.viewer!.path, lines: [], size: 0))
        assertAppearances(of: pane(model), size: Self.size, named: "review-viewer-empty")
        review.select(path: ReviewFixtures.files[2].path)
        review.openFile()
        review.viewer!.apply(ReviewFixtures.chunk(ReviewFixtures.files[2].path, lines: [], size: 48_213, refusal: "binary file"))
        assertAppearances(of: pane(model), size: Self.size, named: "review-viewer-binary")
    }

    @Test func renderedMarkdown() {
        let model = ReviewFixtures.openModel()
        let review = model.review!
        review.select(path: ReviewFixtures.files[1].path)
        review.openFile()
        let viewer = review.viewer!
        viewer.apply(ReviewFixtures.chunk(viewer.path, lines: [
            "# Pairing guide", "", "Pair the **laptop** with the `Studio` over [Tailscale](https://tailscale.com).", "",
            "## Steps", "1. Install", "2. Sign in", "- works offline", "- no open ports", "> Keep the Studio awake.", "---",
            "```sh", "tailscale up", "```", "### Notes",
        ]))
        viewer.showsRendered = true
        assertAppearances(of: pane(model), size: Self.size, named: "review-markdown")
    }

    @Test func askBarOpen() {
        let model = ReviewFixtures.openModel()
        model.review!.beginAsk()
        assertAppearances(of: pane(model), size: Self.size, named: "review-ask")
    }

    @Test func overTheSession() {
        let model = ReviewFixtures.openModel()
        assertAppearances(
            of: RootView(model: model, terminalHost: HostAddress("studio.local"), sidebar: SidebarLayout(isPinned: true)),
            size: SnapshotSize.window, named: "review-over-session")
    }
}
