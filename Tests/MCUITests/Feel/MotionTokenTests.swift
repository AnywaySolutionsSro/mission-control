import SwiftUI
import Testing
@testable import MCUI

/// The motion tokens (spec §8a.5): short, interruptible springs; under Reduce Motion a fade
/// of at most 0.1 s or nothing, and never a scale or an offset.
@MainActor
struct MotionTokenTests {
    @Test func everyTokenIsShortAndInterruptible() {
        for token in Motion.Token.allCases {
            #expect((0.1...0.3).contains(Motion.duration(token, reduceMotion: false)))
            #expect(Motion.duration(token, reduceMotion: true) <= 0.1)
            // A spring: a new target redirects it from where it is.
            #expect(Motion.animation(token, reduceMotion: false) == .spring(
                duration: Motion.duration(token, reduceMotion: false), bounce: Motion.Spec.of(token).bounce))
        }
        #expect(Motion.duration(.sessionSwitch, reduceMotion: false) <= 0.16)
    }

    @Test func reduceMotionRemovesScaleAndOffset() {
        let still: Set<Motion.TransitionKind> = [.opacity, .identity]
        for token in Motion.Token.allCases {
            #expect(Motion.transitionKind(token, reduceMotion: true).isSubset(of: still))
            #expect(Motion.removalKind(token, reduceMotion: true).isSubset(of: still))
        }
    }

    @Test func reduceMotionIsATenthOfASecondFadeOrNothing() {
        for token in Motion.Token.allCases {
            let animation = Motion.animation(token, reduceMotion: true)
            let kinds = Motion.transitionKind(token, reduceMotion: true)
            if animation == nil {
                #expect(kinds == [.identity])
                #expect(Motion.duration(token, reduceMotion: true) == 0)
            } else {
                #expect(animation == .easeOut(duration: 0.1))
                #expect(kinds == [.opacity])
            }
        }
        // Rows arrive often: they simply appear.
        #expect(Motion.animation(.bubbleArrive, reduceMotion: true) == nil)
    }

    @Test func aSessionSwitchIsAFadeWithNoSlide() {
        #expect(Motion.transitionKind(.sessionSwitch, reduceMotion: false) == [.opacity])
        // The old session goes at once: only the new one's fade is ever in flight.
        #expect(Motion.removalKind(.sessionSwitch, reduceMotion: false) == [.identity])
        #expect(Motion.removalKind(.sessionSwitch, reduceMotion: true) == [.identity])
    }

    @Test func whatArrivesMovesAndWhatResolvesShrinks() {
        #expect(Motion.transitionKind(.cardArrive, reduceMotion: false) == [.opacity, .offset])
        #expect(Motion.transitionKind(.cardResolve, reduceMotion: false) == [.opacity, .scale])
        #expect(Motion.transitionKind(.paletteOpen, reduceMotion: false) == [.opacity, .scale])
        #expect(Motion.transitionKind(.completionOpen, reduceMotion: false) == [.opacity, .scale])
        #expect(Motion.transitionKind(.banner, reduceMotion: false) == [.opacity, .offset])
        #expect(Motion.transitionKind(.jumpPill, reduceMotion: false) == [.opacity, .scale])
        #expect(Motion.removalKind(.cardArrive, reduceMotion: false) == [.opacity, .offset])
        // Every token builds its transition, both ways.
        for token in Motion.Token.allCases {
            _ = Motion.transition(token, reduceMotion: false)
            _ = Motion.transition(token, reduceMotion: true)
        }
    }

    @Test func theRowsThePaletteAndTheCardsUseTheirTokens() {
        for reduceMotion in [false, true] {
            #expect(Interaction.rowAnimation(reduceMotion: reduceMotion) == Motion.animation(.bubbleArrive, reduceMotion: reduceMotion))
            #expect(CommandMotion.animation(reduceMotion: reduceMotion) == Motion.animation(.paletteOpen, reduceMotion: reduceMotion))
            _ = CommandMotion.transition(reduceMotion: reduceMotion)
            _ = Interaction.rowTransition(reduceMotion: reduceMotion)
            _ = ArrivalTransition.transition(insertion: .cardArrive, removal: .cardResolve, reduceMotion: reduceMotion)
            _ = ArrivalTransition.transition(insertion: .banner, removal: .banner, reduceMotion: reduceMotion)
        }
    }
}
