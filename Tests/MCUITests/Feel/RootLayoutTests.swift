import AppKit
import Foundation
import SwiftUI
import Testing
@testable import MCUI

/// LOOP1: a change inside the conversation lays the window out again, and that pass must
/// cost only what changed. The laptop's samples showed every pass sizing the whole content
/// a second time at another height: the banners' `.safeAreaInset` asked the content for its
/// minimum height (`InsetViewLayout.primaryMinimum`) to place them, so every state change
/// anywhere (a row's hover, the follower, the clock) measured the whole window twice, about
/// 80 ms on the MacBook.
@MainActor
@Suite(.testWindows, .serialized)
struct RootLayoutTests {
    /// Five follow flips: the conversation is sized only at its own size, never at another
    /// height for the banners above it.
    @Test(.timeLimit(.minutes(15)))
    func aChangeInTheConversationSizesItOnlyAtItsOwnSize() async throws {
        let client = try await ScrollFeelTests.client(remote: true, scale: 2)
        let size = client.scroll.frame.size
        client.probe.reset()
        for _ in 0..<5 {
            client.model.conversationScrolled(distanceFromBottom: 500, byUser: true, in: ScrollFeelTests.session.id)
            await IdleClientTests.settle(client.host)
            client.model.conversationJumpedToLatest(in: ScrollFeelTests.session.id)
            await IdleClientTests.settle(client.host)
        }
        #expect(!client.probe.sizings.isEmpty)
        let elsewhere = client.probe.sizings.filter { $0.width != size.width || $0.height != size.height }
        #expect(elsewhere.isEmpty, "sized at \(elsewhere) besides its own \(size)")
        await client.stop()
    }

    /// The banners sit above the content at their own height and the content takes the rest;
    /// a given size is answered without asking the content, an ideal one by asking it.
    @Test func theBannersSitAboveTheContentWithoutMeasuringIt() {
        let probe = RenderProbe()
        let host = NSHostingView(rootView: TopBannersLayout {
            Color.blue.frame(height: 30)
            SizingProbe(probe: probe) { Color.red.frame(idealWidth: 200, maxWidth: .infinity, idealHeight: 100, maxHeight: .infinity) }
        })
        let window = TestWindow(contentRect: CGRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        defer { window.close() }
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        // Its own size, or the hosting view's ideal question; never a minimum or maximum.
        #expect(probe.sizings.allSatisfy { $0 == ProposedViewSize(width: 400, height: 270) || $0 == .unspecified }, "\(probe.sizings)")
        #expect(host.fittingSize == CGSize(width: 200, height: 130), "ideal: the content's and the banners'")
        #expect(TopBannersLayout.contentFrame(in: CGRect(x: 0, y: 0, width: 400, height: 300), bannerHeight: 30)
            == CGRect(x: 0, y: 30, width: 400, height: 270))
        #expect(TopBannersLayout.contentFrame(in: CGRect(x: 0, y: 0, width: 400, height: 20), bannerHeight: 30)
            == CGRect(x: 0, y: 30, width: 400, height: 0))
    }

    /// LOOP2: with a real banner showing (the connection's), the conversation is placed below
    /// it, and the banners are drawn above the content (`.zIndex(1)`).
    @Test(.timeLimit(.minutes(15)))
    func aShowingBannerPushesTheConversationDown() async throws {
        let client = try await ScrollFeelTests.client(remote: true, scale: 2)
        func top() -> (y: CGFloat, height: CGFloat) {
            let rect = client.scroll.convert(client.scroll.bounds, to: nil)
            return (client.window.contentLayoutRect.maxY - rect.maxY, rect.height)
        }
        #expect(!client.model.showsConnectionBanner)
        let before = top()
        client.model.apply(.failed("Update Octopod on this Mac"))
        #expect(client.model.showsConnectionBanner)
        await IdleClientTests.settle(client.host)
        let after = top()
        #expect(after.y > before.y + 10, "placed below the banner: \(before) then \(after)")
        #expect(after.height < before.height)
        await client.stop()
    }

    /// A filling view answers a size with itself, measures its content only for an ideal
    /// size, and gives the content all of its room.
    @Test func aFillingViewIsNeverMeasuredForItsRoom() {
        let probe = RenderProbe()
        let host = NSHostingView(rootView: VStack(spacing: 0) {
            Color.blue.frame(height: 20)
            SizingProbe(probe: probe) { Color.red.frame(idealWidth: 120, idealHeight: 80) }
                .fillsProposal()
        })
        host.sizingOptions = []
        let window = TestWindow(contentRect: CGRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        defer { window.close() }
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        #expect(probe.sizings.allSatisfy { $0 == ProposedViewSize(width: 300, height: 180) || $0 == .unspecified }, "\(probe.sizings)")
        #expect(probe.sizings.contains(ProposedViewSize(width: 300, height: 180)), "the content gets the whole room")
        #expect(NSHostingView(rootView: Color.red.frame(idealWidth: 120, idealHeight: 80).fillsProposal()).fittingSize
            == CGSize(width: 120, height: 80))
        #expect(NSHostingView(rootView: FillLayout { EmptyView() }).fittingSize == .zero)
    }

    /// Which of the two layouts holds the counted content.
    enum Holder: CaseIterable, Sendable {
        case banners, fill
    }

    /// A panel's move changes the content's width on every frame. In a stack beside a
    /// sibling (the stack then asks for alignment guides), the content is placed once per
    /// width: the layouts answer their guides without placing anything (as `WindowMinimum`
    /// does, FEEL4). The laptop's sample during the sessions list's move showed
    /// `TopBannersLayout.placeSubviews` under `defaultAlignment`, laying the window out a
    /// second time on each frame.
    @Test(.timeLimit(.minutes(15)), arguments: Holder.allCases)
    func aWidthChangePlacesTheContentOnce(holder: Holder) async {
        let counts = MinimumSizeTests.Counts()
        let content = MinimumSizeTests.Counted(counts: counts) { Color.clear }
        let held: AnyView = switch holder {
        case .banners: AnyView(TopBannersLayout { Color.blue.frame(height: 20); content })
        case .fill: AnyView(content.fillsProposal())
        }
        let host = LayoutCountingHost(rootView: AnyView(VStack(spacing: 0) {
            HStack(spacing: 0) { Color.clear.frame(width: 40); held }
            Color.clear.frame(height: 1)
        }))
        host.sizingOptions = []
        let window = TestWindow(contentRect: CGRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        defer { window.close() }
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        await IdleClientTests.settle(host)
        for width in stride(from: 610.0, through: 650.0, by: 10) {
            counts.reset()
            window.setContentSize(CGSize(width: width, height: 400))
            host.layoutSubtreeIfNeeded()
            await IdleClientTests.settle(host, quiet: 5)
            #expect(counts.placed.count == 1, "placed at \(counts.placed) for \(width)")
            #expect(counts.placed.allSatisfy { abs($0 - (width - 40)) < 0.5 }, "placed at \(counts.placed) for \(width)")
        }
    }
}
