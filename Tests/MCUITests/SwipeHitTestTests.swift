import AppKit
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// The catcher's hit test in a real SwiftUI tree, offscreen: a feed of `SuggestionRow`s in a
/// `ScrollView` between a header and a composer, with a toast laid over the top. A swipe may
/// start on a row as drawn, never on the part the composer hides or under the toast.
@MainActor
@Suite(.testWindows, .timeLimit(.minutes(15)))
struct SwipeHitTestTests {
    typealias S = SuggestionFixtures
    static let size = CGSize(width: 460, height: 400)
    static let headerHeight: CGFloat = 50
    static let composerHeight: CGFloat = 80
    /// The toast: 200 wide, centred, 60 to 90 pt from the window's top.
    static let toast = CGRect(x: 130, y: size.height - 90, width: 200, height: 30)

    struct Feed: View {
        let model: AppModel

        var body: some View {
            VStack(spacing: 0) {
                Color.gray.frame(height: SwipeHitTestTests.headerHeight)
                ScrollView {
                    VStack(spacing: Metrics.xxs) {
                        ForEach(model.suggestions.rows) { row in
                            SuggestionRow(model: model, store: model.suggestions, row: row, isSelected: false, onTap: { _ in })
                        }
                    }
                }
                // The composer, a field that takes clicks.
                TextField("Message", text: .constant("")).frame(height: SwipeHitTestTests.composerHeight)
            }
            .overlay(alignment: .top) {
                Button("Undo") {}
                    .frame(width: SwipeHitTestTests.toast.width, height: SwipeHitTestTests.toast.height)
                    .background(Color.red)
                    .padding(.top, SwipeHitTestTests.size.height - SwipeHitTestTests.toast.maxY)
            }
        }
    }

    static func catchers(in view: NSView) -> [SwipeCatcherView] {
        view.subviews.flatMap { ($0 as? SwipeCatcherView).map { [$0] } ?? catchers(in: $0) }
    }

    @Test func aSwipeStartsOnlyOnARowAsDrawn() async throws {
        let model = Models.typical()
        model.apply(.suggestions(items: S.all + S.all.map(Self.copy), more: 0, mutes: []))
        let window = TestWindow(contentRect: CGRect(origin: .zero, size: Self.size), styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: Feed(model: model))
        window.contentView = host
        let laidOut = await eventually {
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            let found = Self.catchers(in: host)
            return found.count == model.suggestions.rows.count && found.allSatisfy { $0.bounds.width > 0 }
        }
        #expect(laidOut)
        let rows = Self.catchers(in: host).map { ($0, $0.convert($0.bounds, to: nil)) }.sorted { $0.1.maxY > $1.1.maxY }
        #expect(rows.allSatisfy { $0.0.enclosingScrollView != nil }, "SwiftUI's ScrollView is an NSScrollView here")

        // The second row from the top, at its centre: well inside the feed, clear of the toast.
        let (second, secondFrame) = try #require(rows.dropFirst().first)
        #expect(!secondFrame.intersects(Self.toast))
        #expect(second.showsRow(at: CGPoint(x: secondFrame.midX, y: secondFrame.midY)))

        // The first row, under the toast: the row shows there, but the toast takes the point.
        let (first, firstFrame) = try #require(rows.first)
        let underToast = CGPoint(x: Self.toast.midX, y: Self.toast.midY)
        #expect(firstFrame.contains(underToast))
        #expect(first.visibleRect.contains(first.convert(underToast, from: nil)))
        #expect(!first.showsRow(at: underToast))
        #expect(first.showsRow(at: CGPoint(x: firstFrame.minX + 40, y: underToast.y)))

        // A row reaching under the composer: never on the part the composer hides.
        let underComposer = CGPoint(x: Self.size.width / 2, y: Self.composerHeight / 2)
        let (hidden, _) = try #require(rows.first { $0.1.contains(underComposer) })
        #expect(hidden.bounds.contains(hidden.convert(underComposer, from: nil)))
        #expect(!hidden.showsRow(at: underComposer))
    }

    /// The same item under another subject, so the feed is long enough to run under the composer.
    static func copy(_ item: Suggestion) -> Suggestion {
        S.item(item.kind, item.subject + "-2", title: item.title, detail: item.detail, facts: item.facts, action: item.action)
    }
}
