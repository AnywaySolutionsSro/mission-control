import SwiftUI
import Testing
@testable import MCUI

/// The motion tokens (spec §8a.5): short, interruptible springs; under Reduce Motion a fade
/// of at most 0.1 s or nothing, and never a scale or an offset.
@MainActor
struct MotionTokenTests {
    @Test func everyTokenIsShort() {
        for token in Motion.Token.allCases {
            #expect((0.1...0.3).contains(Motion.duration(token, reduceMotion: false)))
            #expect(Motion.duration(token, reduceMotion: true) <= 0.1)
            #expect(Motion.spring(token).duration == Motion.duration(token, reduceMotion: false))
        }
        #expect(Motion.duration(.sessionSwitch, reduceMotion: false) <= 0.16)
    }

    /// Each token's spring has as good as arrived by its duration, without overshooting more
    /// than a touch.
    @Test func everySpringSettlesWithinItsDuration() {
        for token in Motion.Token.allCases {
            let spring = Motion.spring(token)
            let duration = Motion.duration(token, reduceMotion: false)
            #expect(spring.value(target: 1.0, time: duration) > 0.9, "\(token)")
            let peak = stride(from: 0.0, through: duration * 2, by: 0.005).map { spring.value(target: 1.0, time: $0) }.max() ?? 0
            #expect(peak < 1.1, "\(token)")
        }
    }

    /// Interruptible: a new target mid-flight starts from where the view is and how fast it
    /// moves (no jump, no stop), unlike a timing curve that starts again from rest.
    @Test func aNewTargetRedirectsARunningSpring() {
        for token in Motion.Token.allCases {
            let spring = Motion.spring(token)
            let mid = 0.05
            let position = spring.value(fromValue: 0.0, toValue: 1.0, initialVelocity: 0.0, time: mid)
            let speed = spring.velocity(fromValue: 0.0, toValue: 1.0, initialVelocity: 0.0, time: mid)
            #expect(speed > 1, "\(token) is moving")
            let redirected = spring.value(fromValue: position, toValue: 2.0, initialVelocity: speed, time: 0)
            let redirectedSpeed = spring.velocity(fromValue: position, toValue: 2.0, initialVelocity: speed, time: 0)
            #expect(abs(redirected - position) < 1e-9)
            #expect(abs(redirectedSpeed - speed) < 1e-6)
            // And it heads for the new target, carrying its speed: ahead of a fresh start.
            let carried = spring.value(fromValue: position, toValue: 2.0, initialVelocity: speed, time: 0.02)
            let fresh = spring.value(fromValue: position, toValue: 2.0, initialVelocity: 0.0, time: 0.02)
            #expect(carried > fresh)
        }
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
            #expect(Motion.animation(token, reduceMotion: false) != nil)
        }
        // Rows arrive often: they simply appear.
        #expect(Motion.animation(.bubbleArrive, reduceMotion: true) == nil)
    }

    @Test func aSessionSwitchIsACrossFadeWithNoSlide() {
        #expect(Motion.transitionKind(.sessionSwitch, reduceMotion: false) == [.opacity])
        #expect(Motion.removalKind(.sessionSwitch, reduceMotion: false) == [.opacity])
    }

    @Test func whatArrivesMovesAndWhatResolvesShrinks() {
        #expect(Motion.transitionKind(.cardArrive, reduceMotion: false) == [.opacity, .offset])
        #expect(Motion.transitionKind(.cardResolve, reduceMotion: false) == [.opacity, .scale])
        #expect(Motion.transitionKind(.paletteOpen, reduceMotion: false) == [.opacity, .scale])
        #expect(Motion.transitionKind(.completionOpen, reduceMotion: false) == [.opacity, .scale])
        #expect(Motion.transitionKind(.banner, reduceMotion: false) == [.opacity, .offset])
        #expect(Motion.transitionKind(.jumpPill, reduceMotion: false) == [.opacity, .scale])
        #expect(Motion.removalKind(.cardArrive, reduceMotion: false) == [.opacity, .offset])
    }

    /// Rows and sessions move only when their container says the change is an arrival; the
    /// rest carry their own spring wherever they are inserted.
    @Test func onlyRowsAndSessionsLeaveTheAnimationToTheirContainer() {
        let left = Motion.Token.allCases.filter { !Motion.carriesAnimation($0) }
        #expect(Set(left) == [.bubbleArrive, .sessionSwitch])
        for token in Motion.Token.allCases {
            _ = Motion.transition(token, reduceMotion: false)
            _ = Motion.transition(token, reduceMotion: true)
        }
    }

    @Test func theRowsThePaletteAndTheCardsUseTheirTokens() {
        for reduceMotion in [false, true] {
            #expect(CommandMotion.animation(reduceMotion: reduceMotion) == Motion.animation(.paletteOpen, reduceMotion: reduceMotion))
            _ = CommandMotion.transition(reduceMotion: reduceMotion)
            _ = Interaction.rowTransition(reduceMotion: reduceMotion)
            _ = ArrivalTransition.transition(insertion: .cardArrive, removal: .cardResolve, reduceMotion: reduceMotion)
            _ = ArrivalTransition.transition(insertion: .banner, removal: .banner, reduceMotion: reduceMotion)
        }
        _ = SessionLeaving.transition
    }
}
