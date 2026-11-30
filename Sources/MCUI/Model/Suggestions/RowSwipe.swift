import CoreGraphics
import Foundation

/// What a two-finger swipe on a suggestion row does: fingers moving right open it (the row's
/// own button), fingers moving left dismiss it (its menu's Dismiss).
public enum SwipeAction: Hashable, Sendable {
    case open, dismiss
}

/// One trackpad scroll event as a row's swipe reads it (`SwipeEvent(_:)` reads an `NSEvent`).
/// The deltas are where the fingers moved, right and down positive, whatever the Mac's
/// scrolling direction setting. A non-finite number is read as 0.
struct SwipeEvent: Equatable, Sendable {
    enum Phase: Equatable, Sendable {
        case began, changed, ended, cancelled
        /// The scroll that runs on after the fingers lift.
        case momentum
        /// Anything else: fingers resting or touching down, or a scroll with no phase.
        case other
    }

    let phase: Phase
    let dx: CGFloat
    let dy: CGFloat
    /// Seconds, from the event's own clock.
    let time: TimeInterval

    init(phase: Phase, dx: CGFloat, dy: CGFloat, time: TimeInterval) {
        self.phase = phase
        self.dx = dx.isFinite ? dx : 0
        self.dy = dy.isFinite ? dy : 0
        self.time = time.isFinite ? time : 0
    }
}

/// A suggestion row's two-finger swipe, with no AppKit in it: fed `SwipeEvent`s, it says
/// whether each one is the row's (so the feed does not scroll with it), where the row is
/// drawn, when the haptic plays, and what the swipe commits when the fingers lift.
///
/// - A gesture is the row's only once it is clearly sideways (`Limits.axisRatio`) past a few
///   points (`Limits.slop`); until then, and for the whole of any other gesture, the feed
///   scrolls as usual. The `began` event is never the row's, so the feed sees every start.
/// - The row then follows the fingers one to one, up to its width. Toward a side the row does
///   not offer it moves a little and stops (`Limits.resistance`), and never commits.
/// - Lifting past `threshold` commits, and so does a flick: fast enough the same way
///   (`Limits.flickSpeed`), far enough (`Limits.flickDistance`) and lifted without a rest.
///   Anything else springs back. Cancel springs back too.
/// - The momentum after a sideways gesture is the row's and does nothing.
struct RowSwipe: Equatable {
    enum Limits {
        /// The share of the row's width that commits.
        static let commitFraction: CGFloat = 0.35
        /// The least distance that commits, whatever the width.
        static let minimumCommit: CGFloat = 64
        /// How far the fingers move before the gesture's axis is decided.
        static let slop: CGFloat = 6
        /// Sideways only when the sideways movement is this many times the vertical one.
        static let axisRatio: CGFloat = 1.5
        /// Points a second, the fingers' way, that make a flick.
        static let flickSpeed: CGFloat = 700
        /// The least distance a flick commits from.
        static let flickDistance: CGFloat = 24
        /// A flick lifted longer than this after the last movement is a rest, not a flick.
        static let flickFreshness: TimeInterval = 0.1
        /// How much of the fingers' movement shows toward a side the row does not offer.
        static let resistance: CGFloat = 0.2
        static let maxResisted: CGFloat = 24
        /// The farthest the fingers are counted, so no sum overflows.
        static let maxTravel: CGFloat = 1_000_000
        /// The fastest speed counted, so a tiny interval never makes an infinite one.
        static let maxSpeed: CGFloat = 1_000_000
        /// The weight of the newest movement in the speed.
        static let speedWeight: CGFloat = 0.6
    }

    enum Stage: Equatable {
        /// No gesture, or one that ended without being the row's.
        case idle
        /// Fingers down, the axis not yet decided.
        case undecided
        /// The feed's scroll, to its end.
        case vertical
        /// The row's swipe.
        case horizontal
        /// The row's swipe ended: its momentum is swallowed until the next gesture.
        case settled
    }

    /// What one event did.
    struct Output: Equatable {
        /// The event is the row's: the feed must not scroll with it.
        var consumed = false
        /// The threshold was just crossed, one way or the other.
        var haptic = false
        /// The row's swipe ended (lifted or cancelled): the row springs back.
        var settled = false
        /// What the lift commits.
        var commit: SwipeAction?
    }

    private(set) var width: CGFloat
    private(set) var allowsOpen: Bool
    private(set) var allowsDismiss: Bool
    private(set) var stage = Stage.idle
    /// Where the fingers are from where the gesture started, sideways.
    private(set) var travel: CGFloat = 0
    /// Where the row is drawn.
    private(set) var offset: CGFloat = 0
    /// What a lift now would commit.
    private(set) var armed: SwipeAction?
    /// Points a second, smoothed.
    private(set) var speed: CGFloat = 0
    private var lastTime: TimeInterval = 0
    private var pending = CGVector.zero

    init(width: CGFloat, allowsOpen: Bool, allowsDismiss: Bool) {
        self.width = width
        self.allowsOpen = allowsOpen
        self.allowsDismiss = allowsDismiss
    }

    /// The row's width and what it offers now (its button can come and go mid-gesture).
    mutating func update(width: CGFloat, allowsOpen: Bool, allowsDismiss: Bool) {
        self.width = width
        self.allowsOpen = allowsOpen
        self.allowsDismiss = allowsDismiss
    }

    /// The distance that commits.
    var threshold: CGFloat {
        max(width * Limits.commitFraction, Limits.minimumCommit)
    }

    mutating func handle(_ event: SwipeEvent) -> Output {
        switch event.phase {
        case .began:
            stage = .undecided
            travel = 0
            offset = 0
            armed = nil
            speed = 0
            lastTime = event.time
            pending = .zero
            // The began event always goes on to the feed's scroll view, which then sees every
            // gesture start, even one this event already locks sideways.
            var output = move(event)
            output.consumed = false
            return output
        case .changed:
            return move(event)
        case .ended, .cancelled:
            return end(event)
        case .momentum:
            return Output(consumed: stage == .settled)
        case .other:
            return Output()
        }
    }

    private mutating func move(_ event: SwipeEvent) -> Output {
        switch stage {
        case .undecided:
            pending = CGVector(dx: pending.dx + event.dx, dy: pending.dy + event.dy)
            guard max(abs(pending.dx), abs(pending.dy)) >= Limits.slop else { return Output() }
            guard abs(pending.dx) >= abs(pending.dy) * Limits.axisRatio else {
                stage = .vertical
                return Output()
            }
            stage = .horizontal
            return follow(pending.dx, at: event.time)
        case .horizontal:
            return follow(event.dx, at: event.time)
        case .idle, .vertical, .settled:
            return Output()
        }
    }

    private mutating func follow(_ dx: CGFloat, at time: TimeInterval) -> Output {
        let moved = Self.bounded(travel + dx, Limits.maxTravel) - travel
        travel += moved
        let interval = time - lastTime
        if interval > 0 {
            let instant = Self.bounded(moved / CGFloat(interval), Limits.maxSpeed)
            speed = speed * (1 - Limits.speedWeight) + instant * Limits.speedWeight
        }
        lastTime = time
        let direction = Self.direction(of: travel)
        let offered = allows(direction)
        offset = offered ? clamped(travel) : Self.resisted(travel)
        let nowArmed = offered && abs(travel) >= threshold ? direction : nil
        let crossed = nowArmed != armed
        armed = nowArmed
        return Output(consumed: true, haptic: crossed)
    }

    private mutating func end(_ event: SwipeEvent) -> Output {
        guard stage == .horizontal else {
            stage = .idle
            return Output()
        }
        let commit = event.phase == .ended ? decision(at: event.time) : nil
        stage = .settled
        offset = 0
        armed = nil
        return Output(settled: true, commit: commit)
    }

    /// What lifting the fingers at `time` commits, if anything.
    private func decision(at time: TimeInterval) -> SwipeAction? {
        let direction = Self.direction(of: travel)
        guard allows(direction) else { return nil }
        let distance = abs(travel)
        if distance >= threshold { return direction }
        let sign: CGFloat = direction == .open ? 1 : -1
        let fresh = time - lastTime <= Limits.flickFreshness
        let flick = fresh && distance >= Limits.flickDistance && speed * sign >= Limits.flickSpeed
        return flick ? direction : nil
    }

    private func allows(_ direction: SwipeAction) -> Bool {
        direction == .open ? allowsOpen : allowsDismiss
    }

    private func clamped(_ value: CGFloat) -> CGFloat {
        width > 0 ? Self.bounded(value, width) : value
    }

    static func direction(of travel: CGFloat) -> SwipeAction {
        travel > 0 ? .open : .dismiss
    }

    static func bounded(_ value: CGFloat, _ limit: CGFloat) -> CGFloat {
        min(max(value, -limit), limit)
    }

    static func resisted(_ travel: CGFloat) -> CGFloat {
        let size = min(abs(travel) * Limits.resistance, Limits.maxResisted)
        return travel < 0 ? -size : size
    }
}
