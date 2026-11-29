import SwiftUI

/// Keeps the model's `FocusCoordinator` in step with what the pointer did: a transient
/// closed by a click (the palette's backdrop, a panel's Close) gives focus back the same way
/// Escape does. Keys reconcile for themselves (`AppModel.handle`).
struct FocusReconciler: ViewModifier {
    let model: AppModel

    func body(content: Content) -> some View {
        content.onChange(of: model.observedTransients(model.focusState), model.reconcileFocus)
    }
}

/// The accent ring of the one thing that has the keyboard, drawn over `shape`.
struct FocusRing<Outline: InsettableShape>: ViewModifier {
    let isFocused: Bool
    let shape: Outline

    static var lineWidth: CGFloat { 2 }

    func body(content: Content) -> some View {
        content.overlay {
            if isFocused {
                shape.strokeBorder(Interaction.focusRing(isFocused: true, rest: .clear), lineWidth: Self.lineWidth)
                    .allowsHitTesting(false)
            }
        }
    }
}

extension View {
    /// Reconciles the model's focus after pointer-driven changes.
    func reconcilesFocus(_ model: AppModel) -> some View {
        modifier(FocusReconciler(model: model))
    }

    /// Draws the focus ring while `isFocused`.
    func focusRing(_ isFocused: Bool, shape: some InsettableShape) -> some View {
        modifier(FocusRing(isFocused: isFocused, shape: shape))
    }
}
