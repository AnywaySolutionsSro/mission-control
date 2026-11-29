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

    /// The view leaves inert (`Inert`): a second click of a double-click on a card's
    /// Approve lands on nothing, not on the card that takes its place.
    @MainActor
    static func transition(insertion: Motion.Token, removal: Motion.Token, reduceMotion: Bool) -> AnyTransition {
        .asymmetric(
            insertion: Motion.transition(insertion, reduceMotion: reduceMotion),
            removal: Motion.transition(removal, reduceMotion: reduceMotion).combined(with: Inert.transition))
    }
}

/// A view on its way out: no clicks, no keyboard focus, nothing for VoiceOver.
struct Inert: ViewModifier {
    let isInert: Bool

    func body(content: Content) -> some View {
        content
            .allowsHitTesting(!isInert)
            .disabled(isInert)
            .accessibilityHidden(isInert)
    }

    /// Inert from the first frame of its removal.
    @MainActor static var transition: AnyTransition {
        .modifier(active: Inert(isInert: true), identity: Inert(isInert: false))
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

/// A session fading out: inert (`Inert`), and its composer never asks for the keyboard.
struct SessionLeaving: ViewModifier {
    let isLeaving: Bool

    func body(content: Content) -> some View {
        content
            .opacity(isLeaving ? 0 : 1)
            .modifier(Inert(isInert: isLeaving))
            .environment(\.sessionIsLeaving, isLeaving)
    }

    /// In by opacity; out by opacity, inert from its first frame.
    @MainActor static var transition: AnyTransition {
        .asymmetric(
            insertion: .opacity,
            removal: .modifier(active: SessionLeaving(isLeaving: true), identity: SessionLeaving(isLeaving: false)))
    }
}
