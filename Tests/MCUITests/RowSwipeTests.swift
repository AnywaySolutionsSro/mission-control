import CoreGraphics
import Foundation
import Testing
@testable import MCUI

/// The two-finger swipe on a suggestion row, as a pure state machine: the axis lock, the
/// threshold, the flick, the spring back, momentum after the gesture, and cancel.
struct RowSwipeTests {
    static let width: CGFloat = 400

    func swipe(open: Bool = true, dismiss: Bool = true) -> RowSwipe {
        RowSwipe(width: Self.width, allowsOpen: open, allowsDismiss: dismiss)
    }

    func event(_ phase: SwipeEvent.Phase, _ dx: CGFloat, _ dy: CGFloat = 0, at time: TimeInterval = 0) -> SwipeEvent {
        SwipeEvent(phase: phase, dx: dx, dy: dy, time: time)
    }

    /// Fingers moving `total` points sideways in `steps` even events, `step` seconds apart.
    func drag(_ machine: inout RowSwipe, total: CGFloat, steps: Int = 10, step: TimeInterval = 0.05) -> [RowSwipe.Output] {
        var outputs = [machine.handle(event(.began, 0, at: 0))]
        for index in 1...steps {
            outputs.append(machine.handle(event(.changed, total / CGFloat(steps), at: Double(index) * step)))
        }
        return outputs
    }

    @Test func theRowFollowsTheFingersOneToOneOnceTheGestureIsSideways() {
        var machine = swipe()
        #expect(machine.handle(event(.began, 2, 0, at: 0)) == .init())
        #expect(machine.offset == 0)
        // Past the slop and clearly sideways: locked, and the row is where the fingers are.
        #expect(machine.handle(event(.changed, 8, 1, at: 0.01)).consumed)
        #expect(machine.offset == 10)
        #expect(machine.handle(event(.changed, 25, 4, at: 0.02)).consumed)
        #expect(machine.offset == 35)
        #expect(machine.handle(event(.changed, -50, 0, at: 0.03)).consumed)
        #expect(machine.offset == -15)
        // Never further than the row is wide.
        _ = machine.handle(event(.changed, -900, 0, at: 0.04))
        #expect(machine.offset == -Self.width)
    }

    @Test func theBeganEventAlwaysPassesOn() {
        var machine = swipe()
        // A began that already moves far sideways locks the axis, but goes to the feed too.
        let began = machine.handle(event(.began, 20, 0))
        #expect(!began.consumed)
        #expect(machine.stage == .horizontal && machine.offset == 20)
        #expect(machine.handle(event(.changed, 10, 0, at: 0.01)).consumed)
        #expect(machine.offset == 30)
    }

    @Test func aVerticalGestureIsNeverTaken() {
        var machine = swipe()
        _ = machine.handle(event(.began, 0, 3))
        #expect(!machine.handle(event(.changed, 4, 10, at: 0.01)).consumed)
        #expect(machine.stage == .vertical)
        // Later sideways movement in the same gesture stays the feed's scroll.
        #expect(!machine.handle(event(.changed, 300, 0, at: 0.02)).consumed)
        #expect(machine.offset == 0)
        #expect(machine.handle(event(.ended, 0, at: 0.03)) == .init())
        #expect(!machine.handle(event(.momentum, 0, 30, at: 0.04)).consumed)
        #expect(machine.stage == .idle)
    }

    @Test func aDiagonalGestureIsLeftToTheFeed() {
        var machine = swipe()
        _ = machine.handle(event(.began, 0, 0))
        // 10 across and 8 down is not clearly sideways.
        #expect(!machine.handle(event(.changed, 10, 8, at: 0.01)).consumed)
        #expect(machine.stage == .vertical)
    }

    @Test func movementUnderTheSlopDecidesNothing() {
        var machine = swipe()
        _ = machine.handle(event(.began, 1, 0))
        #expect(!machine.handle(event(.changed, 3, 0, at: 0.01)).consumed)
        #expect(machine.stage == .undecided && machine.offset == 0)
        #expect(machine.handle(event(.ended, 0, at: 0.02)) == .init())
        #expect(machine.stage == .idle)
    }

    @Test func pastTheThresholdOpensAndBeforeItSpringsBack() {
        var machine = swipe()
        // 35% of 400 is 140.
        #expect(machine.threshold == 140)
        _ = drag(&machine, total: 150, step: 0.2)
        #expect(machine.armed == .open)
        let ended = machine.handle(event(.ended, 0, at: 2.05))
        #expect(ended.commit == .open && ended.settled)
        #expect(machine.offset == 0 && machine.armed == nil && machine.stage == .settled)

        var short = swipe()
        _ = drag(&short, total: 130, step: 0.2)
        #expect(short.armed == nil)
        let back = short.handle(event(.ended, 0, at: 2.05))
        #expect(back.commit == nil && back.settled)
        #expect(short.offset == 0)
    }

    @Test func leftPastTheThresholdDismisses() {
        var machine = swipe()
        _ = drag(&machine, total: -200, step: 0.2)
        #expect(machine.armed == .dismiss)
        #expect(machine.handle(event(.ended, 0, at: 2.05)).commit == .dismiss)
    }

    @Test func aFlickCommitsShortOfTheThreshold() {
        var machine = swipe()
        // 60 points in 0.06 s: 1000 points a second.
        _ = drag(&machine, total: -60, steps: 6, step: 0.01)
        #expect(machine.armed == nil)
        #expect(machine.speed < -700)
        #expect(machine.handle(event(.ended, 0, at: 0.065)).commit == .dismiss)
    }

    @Test func aFlickNeedsDistanceSpeedTheSameWayAndFreshness() {
        // Fast but only 12 points: a twitch, not a flick.
        var twitch = swipe()
        _ = drag(&twitch, total: 12, steps: 2, step: 0.005)
        #expect(twitch.handle(event(.ended, 0, at: 0.011)).commit == nil)
        // Out to the right, then flicked back left: the row is right of centre, so nothing.
        var back = swipe()
        _ = drag(&back, total: 100, steps: 4, step: 0.2)
        _ = back.handle(event(.changed, -30, at: 0.81))
        #expect(back.speed < -700)
        #expect(back.handle(event(.ended, 0, at: 0.815)).commit == nil)
        // Fast, then the fingers rested before lifting: no flick.
        var rested = swipe()
        _ = drag(&rested, total: 60, steps: 6, step: 0.01)
        #expect(rested.handle(event(.ended, 0, at: 0.5)).commit == nil)
    }

    @Test func theHapticPlaysOnceEachWayAcrossTheThreshold() {
        var machine = swipe()
        let outputs = drag(&machine, total: 200, steps: 10)
        #expect(outputs.filter { $0.haptic }.count == 1)
        #expect(outputs.firstIndex { $0.haptic } == 7)
        // Back under it: once more, and disarmed.
        #expect(machine.handle(event(.changed, -100, at: 0.6)).haptic)
        #expect(machine.armed == nil)
        #expect(!machine.handle(event(.changed, -5, at: 0.65)).haptic)
    }

    @Test func aDirectionTheRowDoesNotOfferResistsAndNeverCommits() {
        var machine = swipe(open: false)
        let outputs = drag(&machine, total: 300, step: 0.2)
        #expect(outputs.dropFirst().allSatisfy { $0.consumed })
        #expect(!outputs.contains { $0.haptic })
        #expect(machine.offset == RowSwipe.Limits.maxResisted)
        #expect(machine.armed == nil)
        #expect(machine.handle(event(.ended, 0, at: 2.05)).commit == nil)

        var little = swipe(dismiss: false)
        _ = drag(&little, total: -40, step: 0.2)
        #expect(little.offset == -8)
        var flicked = swipe(dismiss: false)
        _ = drag(&flicked, total: -60, steps: 6, step: 0.01)
        #expect(flicked.handle(event(.ended, 0, at: 0.065)).commit == nil)
    }

    @Test func momentumAfterASwipeIsSwallowedAndIgnored() {
        var machine = swipe()
        _ = drag(&machine, total: 200, step: 0.2)
        #expect(machine.handle(event(.ended, 0, at: 2.05)).commit == .open)
        for index in 1...5 {
            let output = machine.handle(event(.momentum, 40, at: 2.05 + Double(index) * 0.01))
            #expect(output.consumed && output.commit == nil && !output.haptic)
        }
        #expect(machine.offset == 0 && machine.stage == .settled)
        // Stray changes after the end do nothing either.
        #expect(machine.handle(event(.changed, 40, at: 2.2)) == .init())
        // A new gesture starts afresh.
        _ = machine.handle(event(.began, 0, at: 3))
        #expect(machine.stage == .undecided)
        #expect(!machine.handle(event(.momentum, 40, at: 3.1)).consumed)
    }

    @Test func cancelSpringsBackWithoutActing() {
        var machine = swipe()
        _ = drag(&machine, total: -300, step: 0.2)
        #expect(machine.armed == .dismiss)
        let cancelled = machine.handle(event(.cancelled, 0, at: 2.05))
        #expect(cancelled.commit == nil && cancelled.settled)
        #expect(machine.offset == 0 && machine.armed == nil && machine.stage == .settled)
        // A cancel before the axis was decided just ends it.
        var early = swipe()
        _ = early.handle(event(.began, 2, 0))
        #expect(early.handle(event(.cancelled, 0)) == .init())
        #expect(early.stage == .idle)
    }

    @Test func otherPhasesAreLeftAlone() {
        var machine = swipe()
        _ = drag(&machine, total: 50)
        let offset = machine.offset
        #expect(machine.handle(event(.other, 30, at: 0.6)) == .init())
        #expect(machine.offset == offset && machine.stage == .horizontal)
    }

    @Test func anUnmeasuredRowStillNeedsARealDistance() {
        var machine = RowSwipe(width: 0, allowsOpen: true, allowsDismiss: true)
        #expect(machine.threshold == RowSwipe.Limits.minimumCommit)
        _ = drag(&machine, total: 500, step: 0.2)
        // Not clamped to a width it does not know.
        #expect(machine.offset == 500)
    }

    @Test func hostileNumbersAreReadAsNoMovement() {
        let event = SwipeEvent(phase: .changed, dx: .nan, dy: .infinity, time: -.infinity)
        #expect(event.dx == 0 && event.dy == 0 && event.time == 0)
        var machine = swipe()
        _ = machine.handle(self.event(.began, 0))
        _ = machine.handle(self.event(.changed, 20, at: 0.01))
        _ = machine.handle(SwipeEvent(phase: .changed, dx: .greatestFiniteMagnitude, dy: 0, time: .greatestFiniteMagnitude))
        #expect(machine.offset == Self.width)
        #expect(machine.speed.isFinite)
        // Two events at the same instant leave the speed as it was.
        let speed = machine.speed
        _ = machine.handle(SwipeEvent(phase: .changed, dx: 1, dy: 0, time: .greatestFiniteMagnitude))
        #expect(machine.speed == speed)
    }

    @Test func theWidthAndOfferCanChangeMidway() {
        var machine = swipe(open: false)
        machine.update(width: 200, allowsOpen: true, allowsDismiss: true)
        #expect(machine.threshold == 70)
        _ = drag(&machine, total: 80, step: 0.2)
        #expect(machine.armed == .open)
    }
}
