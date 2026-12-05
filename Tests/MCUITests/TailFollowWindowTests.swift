import AppKit
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// The conversation list's follow-tail in a real window (spec §8a.5): following again by a
/// key (End, ⌘↓) or a send, from far up the conversation, takes the list back to the newest
/// row.
@MainActor
@Suite(.testWindows)
struct TailFollowWindowTests {
    @MainActor @Observable final class Stage {
        var rows: [TimelineRow]
        var following = false
        /// Every distance the list reported crossing the follow line, in order.
        var reports: [CGFloat] = []

        init(rows: [TimelineRow]) {
            self.rows = rows
        }
    }

    struct ListStage: View {
        let stage: Stage

        var body: some View {
            ConversationList(
                rows: stage.rows, hasEarlier: false,
                follow: TailFollowInput(
                    follower: stage.following ? TailFollower() : ConversationListActionTests.reading,
                    onScroll: { distance, _ in stage.reports.append(distance) }, onJumpToLatest: {}),
                onShowEarlier: {})
        }
    }

    static func rows(_ count: Int) -> [TimelineRow] {
        TimelineFixtures.rows((0..<count).map { TimelineFixtures.assistant("a-\($0)", TimeInterval($0), "Line \($0)") })
    }

    static func scrollView(in view: NSView?) -> NSScrollView? {
        guard let view else { return nil }
        if let found = view as? NSScrollView { return found }
        return view.subviews.lazy.compactMap { scrollView(in: $0) }.first
    }

    func layout(_ window: NSWindow) {
        window.contentView?.layoutSubtreeIfNeeded()
    }

    @Test func followingAgainFromFarUpScrollsToTheNewestRow() throws {
        let stage = Stage(rows: Self.rows(80))
        let window = TestWindow(
            contentRect: CGRect(x: 0, y: 0, width: 720, height: 520), styleMask: [.titled], backing: .buffered,
            defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ListStage(stage: stage))
        defer {
            window.contentView = nil
            window.close()
        }
        layout(window)
        // The list is scrolled up to its first row, far from the bottom.
        let scrollView = try #require(Self.scrollView(in: window.contentView))
        scrollView.contentView.scroll(to: .zero)
        scrollView.reflectScrolledClipView(scrollView.contentView)
        layout(window)
        let far = try #require(stage.reports.last)
        #expect(far > TailFollower.followDistance)
        // End (or a send) follows again: the list goes back down to the newest row.
        stage.following = true
        layout(window)
        #expect(stage.reports.count == 2)
        let back = try #require(stage.reports.last)
        #expect(back <= TailFollower.followDistance)
    }
}
