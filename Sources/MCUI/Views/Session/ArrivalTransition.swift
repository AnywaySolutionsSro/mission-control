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

    /// A session's view: cross-fades with the next one (`sessionSwitch`), and while it
    /// fades out it is inert (`SessionLeaving`). The fade runs only in an update that
    /// animates: the sessions board animates a switch (`SessionSwitchFade`), nothing else.
    func crossFadesAsSession() -> some View {
        transition(SessionLeaving.transition)
    }
}

extension EnvironmentValues {
    /// The view is a session fading out after a switch: its composer never asks for the
    /// keyboard (`ComposerEditor`).
    @Entry var sessionIsLeaving = false
}

/// A session fading out: no clicks, no keyboard, nothing for VoiceOver, as it fades.
struct SessionLeaving: ViewModifier {
    let isLeaving: Bool

    func body(content: Content) -> some View {
        content
            .opacity(isLeaving ? 0 : 1)
            .allowsHitTesting(!isLeaving)
            .accessibilityHidden(isLeaving)
            .environment(\.sessionIsLeaving, isLeaving)
    }

    /// In by opacity; out by opacity, inert from its first frame.
    @MainActor static var transition: AnyTransition {
        .asymmetric(
            insertion: .opacity,
            removal: .modifier(active: SessionLeaving(isLeaving: true), identity: SessionLeaving(isLeaving: false)))
    }
}
