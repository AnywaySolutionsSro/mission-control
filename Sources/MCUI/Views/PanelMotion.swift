import SwiftUI

/// A side panel beside the open session, as drawn (FEEL1): the sessions list, or the
/// sidebar's slot. The panel's width animates, so every edge of the session moves a little
/// on each frame and none jumps; the vertical layout never changes.
///
/// While the panel moves (`isMoving`), every conversation below keeps the text width it had
/// when the move began (`holdsConversationWidth`, `ConversationList`): its rows are not
/// measured again on each frame, so its scroll place holds. It takes the new width once,
/// when the move settles.
///
/// The view keeps its own copy of the panel's state, set after the model changes, so the
/// hold is in place in the same update as the first frame of the move.
struct PanelMotion: Equatable {
    private(set) var isOpen: Bool
    private(set) var isMoving = false
    private(set) var generation = 0

    init(isOpen: Bool) {
        self.isOpen = isOpen
    }

    /// The panel's spring: a short one with no bounce, so the edges move one way only.
    static let spring = Animation.spring(duration: 0.34, bounce: 0)

    /// The panel's animation: none under Reduce Motion, where the panel simply switches.
    static func animation(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : spring
    }

    /// Starts a move; returns its number, for `settle`.
    mutating func begin() -> Int {
        generation += 1
        isMoving = true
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
        let generation = motion.wrappedValue.begin()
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
    /// A side panel is moving: conversations keep the text width they have (`PanelMotion`).
    @Entry var holdsConversationWidth = false
}

/// Lays its content out at `width` when one is given, at the top leading corner, and takes
/// the width it is offered either way: a conversation whose text width is held fills its
/// scroll view without being measured again, and what overflows is clipped by the scroll
/// view. With no width it is a plain container.
struct HeldWidth: Layout {
    let width: CGFloat?

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let size = subviews.first?.sizeThatFits(inner(proposal)) ?? .zero
        return CGSize(width: proposal.width ?? size.width, height: size.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: inner(proposal))
    }

    func inner(_ proposal: ProposedViewSize) -> ProposedViewSize {
        ProposedViewSize(width: width ?? proposal.width, height: proposal.height)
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
