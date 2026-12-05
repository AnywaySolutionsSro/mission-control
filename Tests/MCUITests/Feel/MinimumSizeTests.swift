import AppKit
import Observation
import SwiftUI
import Testing
@testable import MCUI

/// FEEL4: the window's minimum-size question (`NSHostingView.minSize()`, asked on every
/// layout pass when `sizingOptions` holds `.minSize`) never sizes or places the window's
/// content. FEEL3's `WindowMinimum` answered the size without measuring, but the app's
/// `Window` scene puts its root in a stack, and the stack asks the root for its alignment
/// guides. The `Layout` protocol's default `explicitAlignment` places the subviews to find
/// them, so the whole window was laid out at the minimum size on every pass. FEEL3's tests
/// hosted the root directly, with no stack above it, and never asked.
@MainActor
@Suite(.testWindows, .serialized)
struct MinimumSizeTests {
    /// Each size and place of a `Counted` layout, by the width it was given.
    @MainActor
    final class Counts {
        var sized: [CGFloat] = []
        var placed: [CGFloat] = []

        func reset() {
            sized = []
            placed = []
        }
    }

    /// Counts its sizings and placings; otherwise a plain container that fills its offer.
    /// A change of `mark` lays it out again.
    struct Counted: Layout {
        let counts: Counts
        var mark = false

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            let size = proposal.replacingUnspecifiedDimensions(by: CGSize(width: 10, height: 10))
            MainActor.assumeIsolated { counts.sized.append(size.width) }
            return size
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            MainActor.assumeIsolated { counts.placed.append(bounds.width) }
            for subview in subviews {
                subview.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
            }
        }
    }

    @MainActor @Observable
    final class Flag {
        var on = false
    }

    /// What the window shows: content laid out again whenever `flag` changes.
    struct Content: View {
        let flag: Flag
        let counts: Counts

        var body: some View {
            Counted(counts: counts, mark: flag.on) { Color.clear }
        }
    }

    /// The stack the scene puts the window's root in, beside a sibling (a stack aligns
    /// only two children or more).
    enum Wrapper: CaseIterable, Sendable {
        case vertical, horizontal
    }

    static let minimum = CGSize(width: 300, height: 200)
    static let window = CGSize(width: 640, height: 480)

    static func root(_ wrapper: Wrapper, flag: Flag, counts: Counts, probe: RenderProbe) -> AnyView {
        inSceneStack(
            Content(flag: flag, counts: counts).windowMinimum(width: minimum.width, height: minimum.height, probe: probe),
            wrapper)
    }

    /// `root` as the `Window` scene holds it: in a stack, which asks its alignment guides.
    static func inSceneStack(_ root: some View, _ wrapper: Wrapper = .vertical) -> AnyView {
        switch wrapper {
        case .vertical: AnyView(VStack(spacing: 0) { root; Color.clear.frame(height: 0) })
        case .horizontal: AnyView(HStack(spacing: 0) { root; Color.clear.frame(width: 0) })
        }
    }

    /// A state change lays the window out again, and the hosting view asks its minimum
    /// again: the content is sized and placed only at the window's width, never at the
    /// minimum's. In a vertical stack (horizontal guides) and a horizontal one (vertical).
    @Test(.timeLimit(.minutes(15)), arguments: Wrapper.allCases)
    func theMinimumQuestionNeverSizesOrPlacesTheContent(wrapper: Wrapper) async {
        let flag = Flag()
        let counts = Counts()
        let probe = RenderProbe()
        let host = LayoutCountingHost(rootView: Self.root(wrapper, flag: flag, counts: counts, probe: probe))
        host.sizingOptions = [.minSize]
        let window = TestWindow(
            contentRect: CGRect(origin: .zero, size: Self.window), styleMask: [.titled, .resizable], backing: .buffered,
            defer: false)
        defer { window.close() }
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        host.layoutSubtreeIfNeeded()
        await IdleClientTests.settle(host)
        #expect(window.contentMinSize == Self.minimum)
        for _ in 0..<5 {
            counts.reset()
            probe.reset()
            flag.on.toggle()
            host.layoutSubtreeIfNeeded()
            await IdleClientTests.settle(host, quiet: 5)
            #expect(probe.minimumSizings >= 1, "the minimum was asked again")
            #expect(!counts.placed.isEmpty, "the content was laid out again")
            #expect(counts.sized.allSatisfy { $0 == Self.window.width }, "sized at \(counts.sized)")
            #expect(counts.placed.allSatisfy { $0 == Self.window.width }, "placed at \(counts.placed)")
        }
        #expect(window.contentMinSize == Self.minimum)
    }
}
