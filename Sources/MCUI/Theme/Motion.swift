import SwiftUI

/// Short springs. Nothing decorative ever delays an action.
public enum Motion {
    /// Cards arriving or resolving.
    public static let card = Animation.spring(duration: 0.25, bounce: 0.12)
    /// Selection, hover and other small state changes.
    public static let quick = Animation.snappy(duration: 0.16)
    /// Toasts and overlays.
    public static let overlay = Animation.spring(duration: 0.3, bounce: 0.18)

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
