import AppKit
import MCProtocol
import Observation
import SwiftUI
import Testing
@testable import MCUI

/// The real views in a window, where SwiftUI decides: text that streams does not animate,
/// and a reading user's row stays where it is (spec §8a.5, audit F4 and F16).
@MainActor
@Suite(.testWindows, .serialized)
struct StreamingViewTests {
    /// A window that is never shown, with `view` as its content, laid out.
    @MainActor final class Stage<Content: View> {
        let host: NSHostingView<Content>
        let window: NSWindow

        init(_ view: Content, size: CGSize) {
            host = NSHostingView(rootView: view)
            window = TestWindow(
                contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: true)
            window.contentView = host
            settle()
        }

        /// Lets SwiftUI update and lays the window out, a few times over.
        func settle(_ turns: Int = 6) {
            for _ in 0..<turns {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                host.layoutSubtreeIfNeeded()
            }
        }

        /// Settles until `done` holds (at most 200 turns), and says whether it did.
        func settle(until done: () -> Bool) -> Bool {
            for _ in 0..<200 where !done() {
                settle(1)
            }
            return done()
        }

        /// What the window draws now, drawn in a fresh autorelease pool (`inFreshPool`).
        func picture() -> Data? {
            inFreshPool {
                guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
                host.cacheDisplay(in: host.bounds, to: rep)
                return rep.representation(using: .png, properties: [:])
            }
        }

        /// The top `share` of what the window draws now, without its trailing edge (where
        /// a scroller may show): the pixels, so two pictures are equal when nothing moved.
        func picture(top share: CGFloat) -> Data? {
            inFreshPool {
                guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
                host.cacheDisplay(in: host.bounds, to: rep)
                let area = CGRect(x: 0, y: 0, width: CGFloat(rep.pixelsWide) * 0.9, height: CGFloat(rep.pixelsHigh) * share)
                return rep.cgImage?.cropping(to: area.integral)?.dataProvider?.data as Data?
            }
        }

        var scrollView: NSScrollView? {
            Self.find(in: host)
        }

        static func find(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            return view.subviews.lazy.compactMap(find).first
        }
    }

    // MARK: Motion

    @MainActor @Observable final class Reply {
        var text: String

        init(_ text: String) {
            self.text = text
        }
    }

    /// A reply inside an animation that would take ten minutes: whatever animates is still
    /// at its start when the picture is taken.
    struct SlowlyAnimated: View {
        let reply: Reply
        let rowId: String?

        var body: some View {
            AssistantText(text: reply.text, rowId: rowId)
                .animation(.linear(duration: 600), value: reply.text)
                .frame(width: 360, height: 300, alignment: .topLeading)
        }
    }

    static let short = "First paragraph.\n\nSecond paragraph, which the first pushes down."
    static let grown = "First paragraph, grown: " + String(repeating: "more words that wrap the line ", count: 8)
        + "\n\nSecond paragraph, which the first pushes down."

    /// What the text looks like right after it grew inside the slow animation, and what
    /// it looks like when drawn with the grown text from the start.
    func pictures(rowId: String?) throws -> (afterGrowing: Data, settled: Data) {
        let size = CGSize(width: 360, height: 300)
        let reply = Reply(Self.short)
        let stage = Stage(SlowlyAnimated(reply: reply, rowId: rowId), size: size)
        let before = try #require(stage.picture())
        reply.text = Self.grown
        stage.settle()
        let after = try #require(stage.picture())
        #expect(after != before)
        let fresh = Stage(SlowlyAnimated(reply: Reply(Self.grown), rowId: rowId.map { $0 + "-fresh" }), size: size)
        return (after, try #require(fresh.picture()))
    }

    /// The probe itself: text that is not a conversation row does animate here, so the
    /// second paragraph has not arrived where it will rest. Without this, the next test
    /// would pass for any view.
    /// Skipped on the slow CI runner (SlowRunner): there the picture did not change after the text grew.
    @Test(.disabled(if: SlowRunner.isSet, "frame-exact; the Studio gate runs it"))
    func theProbeSeesTextThatAnimates() throws {
        let pictures = try pictures(rowId: nil)
        #expect(pictures.afterGrowing != pictures.settled)
    }

    /// A conversation row's text is where it will rest at once: `MarkdownBlocksView.still`
    /// took the animation out of its transaction. Remove that modifier and this fails.
    @Test func aRowsTextNeverAnimatesAsItGrows() throws {
        let pictures = try pictures(rowId: "motion-\(UUID().uuidString)")
        #expect(pictures.afterGrowing == pictures.settled)
    }

    // MARK: Reading position

    @MainActor @Observable final class Conversation {
        var rows: [TimelineRow]
        /// The list's own reports drive it, as the model's store does.
        var follower = TailFollower()
        /// The row the list's scroll position names (`ConversationList.cursorId`).
        var positionId: String?
        var isFollowing: Bool { follower.isFollowing }

        init(_ rows: [TimelineRow]) {
            self.rows = rows
        }
    }

    struct Listed: View {
        let conversation: Conversation

        var body: some View {
            ConversationList(
                rows: conversation.rows, hasEarlier: false,
                follow: TailFollowInput(
                    follower: conversation.follower,
                    onScroll: { conversation.follower = conversation.follower.scrolled(distanceFromBottom: $0, byUser: $1) },
                    onJumpToLatest: {}),
                cursorId: conversation.positionId,
                onShowEarlier: {}
            )
            .frame(width: 600, height: 500)
        }
    }

    static func message(_ number: Int) -> TimelineRow {
        .user(id: "u-\(number)", at: Fixtures.now, text: "Message \(number) of the conversation.")
    }

    static func reply(paragraphs: Int) -> TimelineRow {
        let text = (0..<paragraphs).map { "Paragraph \($0) of the reply that streams at the end." }.joined(separator: "\n\n")
        return .assistant(id: "streaming-\(Self.replyId)", at: Fixtures.now, text: text)
    }

    static let replyId = UUID().uuidString

    /// Leaves the list where a user's scroll up to `rowId` leaves it: its scroll position
    /// names that row (as SwiftUI records a user's scroll in a list of scroll targets), and
    /// the follower has the list's report of a user's scroll away from the bottom
    /// (`TailFollowInput.onScroll` with `byUser`). Synthetic trackpad events move a window's
    /// scroll view only when the system routes them to it, which an unshown window on a
    /// machine with its display asleep does not get, so they cannot drive this test.
    func readUp(to rowId: String, in conversation: Conversation) {
        conversation.positionId = rowId
        conversation.follower = conversation.follower.scrolled(distanceFromBottom: 1_000, byUser: true)
    }

    /// Moves the list by `points` through its clip view, as any scroll does.
    func nudge(_ scroll: NSScrollView, by points: CGFloat) {
        let clip = scroll.contentView
        clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: clip.bounds.origin.y - points))
        scroll.reflectScrolledClipView(clip)
    }

    /// The list's offset from the top of its content, the content's height, and so the
    /// distance from the viewport's top to the content's bottom.
    struct Place {
        let offset: CGFloat
        let height: CGFloat
        var fromBottom: CGFloat { height - offset }

        @MainActor init(_ scroll: NSScrollView) {
            offset = scroll.contentView.bounds.origin.y
            height = scroll.documentView?.frame.height ?? 0
        }
    }

    @Test func aReadingUsersRowStaysPutWhileTheReplyGrowsAndRowsArriveAbove() throws {
        let conversation = Conversation((100..<160).map(Self.message) + [Self.reply(paragraphs: 1)])
        let stage = Stage(Listed(conversation: conversation), size: CGSize(width: 600, height: 500))
        let scroll = try #require(stage.scrollView)
        let atBottom = Place(scroll)
        #expect(atBottom.height > 1_500)
        // Following: the list is at its bottom, and stays there as the reply grows.
        #expect(abs(atBottom.offset + scroll.contentView.bounds.height - atBottom.height) < 1)
        conversation.rows[conversation.rows.count - 1] = Self.reply(paragraphs: 10)
        #expect(stage.settle { Place(scroll).height > atBottom.height })
        stage.settle()
        let followed = Place(scroll)
        #expect(abs(followed.offset + scroll.contentView.bounds.height - followed.height) < 1)
        #expect(followed.offset > atBottom.offset + 100)

        // The user scrolls up a little to read: the list stops following. The top of the
        // reply is still in view at the bottom, the messages before it fill the rest.
        readUp(to: "u-157", in: conversation)
        #expect(stage.settle { Place(scroll).offset < followed.offset - 100 })
        #expect(!conversation.isFollowing)
        stage.settle()
        let reading = Place(scroll)
        #expect(reading.offset < followed.offset - 100)
        let read = try #require(stage.picture(top: 0.5))

        // The reply below keeps growing: the rows in view do not move.
        for paragraphs in [14, 20, 30] {
            let before = Place(scroll)
            conversation.rows[conversation.rows.count - 1] = Self.reply(paragraphs: paragraphs)
            #expect(stage.settle { Place(scroll).height > before.height }, "the reply at \(paragraphs) paragraphs is laid out")
            stage.settle()
            #expect(abs(Place(scroll).offset - reading.offset) < 0.5, "reply at \(paragraphs) paragraphs")
            #expect(stage.picture(top: 0.5) == read, "reply at \(paragraphs) paragraphs")
        }

        // Rows arrive above ("Show earlier"): the content above grows, and the rows in view
        // are drawn exactly where they were.
        let before = Place(scroll)
        conversation.rows = (60..<100).map(Self.message) + conversation.rows
        #expect(stage.settle { Place(scroll).offset > before.offset + 500 })
        stage.settle()
        #expect(stage.picture(top: 0.5) == read)
        #expect(!conversation.isFollowing)

        // The probe sees a row that moves: one line of scrolling changes the picture.
        nudge(scroll, by: 30)
        stage.settle()
        #expect(stage.picture(top: 0.5) != read)
    }
}
