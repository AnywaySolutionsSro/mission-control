import SwiftUI

/// Short springs. Nothing decorative ever delays an action.
public enum Motion {
    /// Cards arriving or resolving.
    public static let card = Animation.spring(duration: 0.25, bounce: 0.12)
    /// Selection, hover and other small state changes.
    public static let quick = Animation.snappy(duration: 0.16)
    /// Toasts and overlays.
    public static let overlay = Animation.spring(duration: 0.3, bounce: 0.18)
    /// The sidebar expanding from its rail and collapsing back, and the side panels beside
    /// the session (`PanelMotion`): no bounce, so their edges move one way, in step.
    public static let sidebarSpring = Animation.spring(duration: 0.34, bounce: 0)

    /// A sidebar element answering the pointer: a quick fade in.
    public static let hoverFade = Animation.easeOut(duration: 0.12)

    /// The hover fade: none under Reduce Motion, where the highlight simply appears.
    public static func hover(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : hoverFade
    }

    /// The sidebar's animation: none under Reduce Motion, where it simply switches.
    public static func sidebar(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : sidebarSpring
    }

    @MainActor public static var cardTransition: AnyTransition {
        .asymmetric(
            insertion: .move(edge: .top).combined(with: .opacity),
            removal: .scale(scale: 0.97).combined(with: .opacity)
        )
    }

    @MainActor public static var toastTransition: AnyTransition {
        .move(edge: .bottom).combined(with: .opacity)
    }
}
