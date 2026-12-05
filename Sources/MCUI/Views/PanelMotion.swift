import SwiftUI

/// A side panel beside the open session, as drawn (FEEL1): the sessions list, or the
/// sidebar's slot. The panel's width animates, so every edge of the session moves a little
/// on each frame and none jumps; the vertical layout never changes.
///
/// While the panel moves (`isMoving`), every conversation below holds its text width
/// (`conversationWidthChange`, `ConversationList`): its rows are not measured again on each
/// frame, so its scroll place holds. A conversation that widens keeps its start width and
/// takes the new one once, when the move settles; one that narrows takes its end width on
/// the first frame, so no row is ever cut by its scroll view.
///
/// The view keeps its own copy of the panel's state, set after the model changes, so the
/// hold is in place in the same update as the first frame of the move.
struct PanelMotion: Equatable {
    private(set) var isOpen: Bool
    private(set) var isMoving = false
    private(set) var generation = 0

    init(isOpen: Bool) {
        self.isOpen = isOpen
        target = isOpen
    }

    /// The panel's animation: the sidebar's own spring, so the sidebar's edge and its slot
    /// move in step; none under Reduce Motion, where the panel simply switches.
    static func animation(reduceMotion: Bool) -> Animation? {
        Motion.sidebar(reduceMotion: reduceMotion)
    }

    /// How the session's width changes while the panel moves: narrower by `width` while it
    /// opens, wider by as much while it closes; nil at rest.
    func widthChange(narrowingBy width: CGFloat) -> CGFloat? {
        guard isMoving else { return nil }
        return target ? -width : width
    }

    /// Two panels' changes together (the sidebar's slot outside, the list inside).
    static func combined(_ outer: CGFloat?, _ inner: CGFloat?) -> CGFloat? {
        guard outer != nil || inner != nil else { return nil }
        return (outer ?? 0) + (inner ?? 0)
    }

    /// Where the latest move goes. Set with `isMoving`, before `isOpen` changes, so a view
    /// that sees the move start sees which way it goes.
    private(set) var target: Bool

    /// Starts a move toward `open`; returns its number, for `settle`.
    mutating func begin(open: Bool) -> Int {
        generation += 1
        isMoving = true
        target = open
        return generation
    }

    /// The panel's new place.
    mutating func place(open: Bool) {
        isOpen = open
    }

    /// The move numbered `generation` settled. An older move, overtaken by a newer one,
    /// settles nothing.
    mutating func settle(_ generation: Int) {
        if generation == self.generation {
            isMoving = false
        }
    }

    /// Moves `motion` to `open`: with `animation`, holding the conversations' width until
    /// the spring settles; with none (Reduce Motion), at once.
    @MainActor static func move(_ motion: Binding<PanelMotion>, to open: Bool, animation: Animation?) {
        guard motion.wrappedValue.isOpen != open else { return }
        let generation = motion.wrappedValue.begin(open: open)
        guard let animation else {
            motion.wrappedValue.place(open: open)
            motion.wrappedValue.settle(generation)
            return
        }
        withAnimation(animation, completionCriteria: .removed) {
            motion.wrappedValue.place(open: open)
        } completion: {
            motion.wrappedValue.settle(generation)
        }
    }
}

extension EnvironmentValues {
    /// A side panel is moving, and the conversations' width changes by this much (negative
    /// when they narrow); nil while no panel moves (`PanelMotion`).
    @Entry var conversationWidthChange: CGFloat?
}

/// Lays its content out at `width` when one is given, at the top leading corner, but never
/// wider than the width offered (a window made narrower during a move wins), and takes the
/// width offered: a conversation whose text width is held fills its scroll view without
/// being measured again, and no row is ever cut by it. With no width it is a plain
/// container.
struct HeldWidth: Layout {
    let width: CGFloat?

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let size = subviews.first?.sizeThatFits(inner(proposal)) ?? .zero
        return CGSize(width: proposal.width ?? size.width, height: size.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: inner(proposal))
    }

    /// The held width, no wider than offered; the offered width when none is held.
    func inner(_ proposal: ProposedViewSize) -> ProposedViewSize {
        let offered = proposal.width ?? .infinity
        return ProposedViewSize(width: min(width ?? offered, offered), height: proposal.height)
    }
}

/// The content in `HeldWidth`, always, so holding a width or letting it go never changes
/// the content's identity; with no width the content fills the width offered, as before.
struct HoldsWidth: ViewModifier {
    let width: CGFloat?

    func body(content: Content) -> some View {
        HeldWidth(width: width) { content }
    }
}

/// Adds a panel's width change to the one from further out (`PanelMotion.combined`). The
/// outer change is read here, not by the view that applies this: that view is not drawn
/// again on each step of an outer panel's move.
struct AddsWidthChange: ViewModifier {
    let inner: CGFloat?
    @Environment(\.conversationWidthChange) private var outer

    func body(content: Content) -> some View {
        content.environment(\.conversationWidthChange, PanelMotion.combined(outer, inner))
    }
}
