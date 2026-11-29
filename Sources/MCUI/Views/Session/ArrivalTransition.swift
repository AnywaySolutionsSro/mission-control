import SwiftUI

/// How a view arrives and leaves: a `Motion` token's transition, under the user's Reduce
/// Motion setting. The transition carries its own animation, so the view moves with its
/// token whatever update inserts it, and no animation spreads to its neighbours: the
/// conversation and the composer around a card that arrives do not move with it.
struct ArrivalTransition: ViewModifier {
    let insertion: Motion.Token
    let removal: Motion.Token
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.transition(Self.transition(insertion: insertion, removal: removal, reduceMotion: reduceMotion))
    }

    @MainActor
    static func transition(insertion: Motion.Token, removal: Motion.Token, reduceMotion: Bool) -> AnyTransition {
        if insertion == removal {
            return Motion.transition(insertion, reduceMotion: reduceMotion)
        }
        return .asymmetric(
            insertion: Motion.transition(insertion, reduceMotion: reduceMotion),
            removal: Motion.transition(removal, reduceMotion: reduceMotion))
    }
}

extension View {
    /// Arrives and leaves with `token`.
    func arrives(_ token: Motion.Token) -> some View {
        modifier(ArrivalTransition(insertion: token, removal: token))
    }

    /// A card: arrives with `cardArrive`, leaves with `cardResolve` once answered.
    func arrivesAsCard() -> some View {
        modifier(ArrivalTransition(insertion: .cardArrive, removal: .cardResolve))
    }
}
