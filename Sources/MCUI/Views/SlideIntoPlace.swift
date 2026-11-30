import SwiftUI

/// A panel opening or closing beside a view moves that view by a slide, not by a frame that
/// changes on every frame (FEEL1).
///
/// The view's layout jumps to its new place and size at once, in one layout pass: a long
/// conversation is measured once, its scroll view keeps its row, and nothing in it is built
/// again. Only an offset animates, from where the view was drawn to where it now is. The
/// offset is drawn, not laid out, so the frames between cost no layout at all.
///
/// `progress` is 1 at the open place and 0 at the closed one; it is the only value that
/// animates. `delta` runs from the closed place to the open one, and `isOpen` is the place
/// the layout already holds.
struct SlideIntoPlace: ViewModifier, Animatable {
    var progress: CGFloat
    let delta: CGSize
    let isOpen: Bool

    init(isOpen: Bool, delta: CGSize) {
        progress = isOpen ? 1 : 0
        self.delta = delta
        self.isOpen = isOpen
    }

    nonisolated var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        content.offset(Self.offset(progress: progress, delta: delta, isOpen: isOpen))
    }

    /// Where the view is drawn, from its layout place: zero at rest, and between the two
    /// places while `progress` runs.
    nonisolated static func offset(progress: CGFloat, delta: CGSize, isOpen: Bool) -> CGSize {
        let travelled = progress - (isOpen ? 1 : 0)
        return CGSize(width: delta.width * travelled, height: delta.height * travelled)
    }
}

extension View {
    /// Slides into the place a panel beside it gives it (`SlideIntoPlace`), with `animation`
    /// for the slide alone: nothing inside the view animates with it. Under Reduce Motion
    /// the caller passes nil, and the view simply moves.
    func slidesIntoPlace(isOpen: Bool, delta: CGSize, animation: Animation?) -> some View {
        self.animation(animation) { content in
            content.modifier(SlideIntoPlace(isOpen: isOpen, delta: delta))
        }
    }
}
