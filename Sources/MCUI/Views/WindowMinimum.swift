import SwiftUI

/// The window's root: it holds the window at no less than `minimum` without measuring the
/// views inside to find out (FEEL3).
///
/// AppKit asks the window's hosting view for its minimum size on layout passes, and SwiftUI
/// answers by sizing the root for a zero proposal. Behind `.frame(minWidth:minHeight:)` that
/// sized the whole window (the header's choices, the conversation) a second time on every
/// pass. Here a proposal at or below the minimum is answered with the minimum, and a larger
/// one with itself: the content fills whatever the window offers, as before. Only an ideal
/// size (a nil proposal) asks the content. The content is placed centred in the bounds,
/// with the bounds' size, as the frame did.
///
/// It has no alignment guides of its own (FEEL4). The app's `Window` scene puts the root in
/// a stack, and the stack asks it for its guides while answering the minimum question. The
/// `Layout` protocol's default answer places the subviews to find theirs, which laid the
/// whole window out at the minimum size on every pass; nil (the stack's default guide)
/// measures nothing.
///
/// With a `RenderProbe` (performance diagnostics, tests) it counts its layout passes and the
/// minimum-size questions, and times both.
struct WindowMinimum: Layout {
    let minimum: CGSize
    var probe: RenderProbe?

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let start = probe == nil ? nil : ContinuousClock.now
        let size = Self.size(for: proposal, minimum: minimum) {
            subviews.first?.sizeThatFits(.unspecified) ?? .zero
        }
        if let start, let probe {
            let isMinimum = Self.asksMinimum(proposal, minimum: minimum)
            let elapsed = ContinuousClock.now - start
            MainActor.assumeIsolated { probe.noteRootSizing(isMinimum: isMinimum, took: elapsed) }
        }
        return size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let start = probe == nil ? nil : ContinuousClock.now
        subviews.first?.place(at: CGPoint(x: bounds.midX, y: bounds.midY), anchor: .center, proposal: ProposedViewSize(bounds.size))
        if let start, let probe {
            let elapsed = ContinuousClock.now - start
            MainActor.assumeIsolated { probe.noteRootLayout(took: elapsed) }
        }
    }

    func explicitAlignment(
        of guide: HorizontalAlignment, in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
    ) -> CGFloat? {
        nil
    }

    func explicitAlignment(
        of guide: VerticalAlignment, in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
    ) -> CGFloat? {
        nil
    }

    /// The size for `proposal`: each dimension at least `minimum`, the proposal's own when
    /// larger. `ideal` (the content's ideal size) is asked only when a dimension is nil.
    static func size(for proposal: ProposedViewSize, minimum: CGSize, ideal: () -> CGSize) -> CGSize {
        let idealSize = proposal.width == nil || proposal.height == nil ? ideal() : .zero
        return CGSize(
            width: max(proposal.width ?? idealSize.width, minimum.width),
            height: max(proposal.height ?? idealSize.height, minimum.height))
    }

    /// Whether `proposal` asks for the minimum: a dimension at or below it (AppKit's
    /// minimum-size question proposes zero).
    static func asksMinimum(_ proposal: ProposedViewSize, minimum: CGSize) -> Bool {
        (proposal.width.map { $0 <= minimum.width } ?? false) || (proposal.height.map { $0 <= minimum.height } ?? false)
    }
}

extension View {
    /// The window's root, at least `width` × `height` (`WindowMinimum`).
    func windowMinimum(width: CGFloat, height: CGFloat, probe: RenderProbe? = nil) -> some View {
        WindowMinimum(minimum: CGSize(width: width, height: height), probe: probe) { self }
    }
}
