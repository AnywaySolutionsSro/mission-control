import SwiftUI

/// The window's banners above its content (connection, recovery, grants, queued actions):
/// the banners at their own height on top, the content in the rest (LOOP1).
///
/// It replaced `.safeAreaInset(edge: .top)`, which placed the banners by asking the content
/// for its minimum height (`InsetViewLayout.primaryMinimum`): every layout pass of the
/// window (a row's hover, the follower, the clock, each frame of a panel's move) sized the
/// whole content a second time at another height, about 80 ms on the MacBook. Given a size,
/// this answers it without asking the content; only an ideal (unspecified) question
/// measures the content.
///
/// Subviews: the banners first, then the content.
struct TopBannersLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        if let width = proposal.width, let height = proposal.height {
            return CGSize(width: width, height: height)
        }
        let banners = bannerSize(subviews, width: proposal.width)
        let content = subviews[1].sizeThatFits(proposal)
        return CGSize(width: max(banners.width, content.width), height: banners.height + content.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let height = bannerSize(subviews, width: bounds.width).height
        // Centred, as the inset placed them.
        subviews[0].place(
            at: CGPoint(x: bounds.midX, y: bounds.minY), anchor: .top, proposal: ProposedViewSize(width: bounds.width, height: height))
        let content = Self.contentFrame(in: bounds, bannerHeight: height)
        subviews[1].place(at: content.origin, proposal: ProposedViewSize(content.size))
    }

    /// No guides of its own: placing the subviews to find them would lay the content out
    /// again (the protocol's default; see `WindowMinimum`, FEEL4).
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

    private func bannerSize(_ subviews: Subviews, width: CGFloat?) -> CGSize {
        subviews[0].sizeThatFits(ProposedViewSize(width: width, height: nil))
    }

    /// The content's frame: everything below the banners (nothing when they take it all).
    static func contentFrame(in bounds: CGRect, bannerHeight: CGFloat) -> CGRect {
        CGRect(x: bounds.minX, y: bounds.minY + bannerHeight, width: bounds.width, height: max(bounds.height - bannerHeight, 0))
    }
}
