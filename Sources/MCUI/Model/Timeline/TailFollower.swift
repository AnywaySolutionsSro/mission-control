import CoreGraphics

/// Whether the conversation list sticks to its newest row (spec §8a.5). Pure, so the scroll
/// rules are unit-tested; the list feeds it scroll geometry and new batches, and does what
/// it says.
///
/// - The list follows only while the user is within `followDistance` of the bottom.
/// - Only the user moves the list off the tail: geometry changes while the user is not
///   interacting (our own `scrollTo`, a row growing) never stop following.
/// - While following, new rows scroll to the bottom; otherwise they are counted for the
///   "↓ N new" pill, until the list is back at the bottom or the pill is used. Nothing
///   scrolls a reading user down.
/// - Content that grows above the viewport moves the offset by as much, without motion,
///   so the line the user reads stays still.
public struct TailFollower: Equatable, Sendable {
    /// How close to the bottom, in points, still counts as at the bottom.
    public static let followDistance: CGFloat = 40

    /// What the list does with its scroll offset after its content grew.
    public enum ScrollAdjustment: Equatable, Sendable {
        /// Scroll to the newest row.
        case followToBottom
        /// Move the offset down by this many points at once, with no animation.
        case offsetWithoutAnimation(CGFloat)
        /// Leave the offset alone.
        case none
    }

    public enum Decision: Equatable, Sendable {
        case stay
        case scrollToBottom
        /// Show "↓ N new" with this count.
        case showNew(Int)
    }

    public private(set) var isFollowing = true
    /// New rows that arrived while not following.
    public private(set) var unseenCount = 0

    public init() {}

    /// Whether `distance` (points from the list's bottom edge) counts as at the bottom. A
    /// bounce past the bottom is negative and counts; a value that is not a number does not.
    public static func isNearBottom(distanceFromBottom distance: CGFloat) -> Bool {
        distance <= followDistance
    }

    /// The list moved to `distanceFromBottom`; `byUser` when the user scrolled it. Near the
    /// bottom it follows again; away from it only the user's own scroll stops following.
    public func scrolled(distanceFromBottom: CGFloat, byUser: Bool) -> TailFollower {
        var next = self
        next.scrolled(isNearBottom: Self.isNearBottom(distanceFromBottom: distanceFromBottom), userInteracting: byUser)
        return next
    }

    /// The content grew by `delta` points, above the viewport (earlier rows loading) or
    /// below it (new output). Growth above keeps the visible rows still; growth below
    /// follows only while following. Nothing else moves the list.
    public func contentGrew(by delta: CGFloat, aboveViewport: Bool) -> (TailFollower, scroll: ScrollAdjustment) {
        guard delta.isFinite, delta > 0 else { return (self, .none) }
        if aboveViewport {
            return (self, .offsetWithoutAnimation(delta))
        }
        return (self, isFollowing ? .followToBottom : .none)
    }

    /// The "Jump to latest" pill shows while the list does not follow.
    public var showsJumpToLatest: Bool { !isFollowing }

    /// The list's scroll position changed. `userInteracting` is true while the user drags
    /// or the list decelerates from a user's scroll.
    public mutating func scrolled(isNearBottom: Bool, userInteracting: Bool) {
        if isNearBottom {
            isFollowing = true
            unseenCount = 0
        } else if userInteracting {
            isFollowing = false
        }
    }

    /// A batch added `newCount` rows.
    public mutating func received(newCount: Int, isNearBottom: Bool, userInteracting: Bool) -> Decision {
        guard newCount > 0 else { return .stay }
        if !userInteracting, isFollowing || isNearBottom {
            isFollowing = true
            unseenCount = 0
            return .scrollToBottom
        }
        unseenCount += newCount
        return .showNew(unseenCount)
    }

    /// The "↓ N new" capsule was clicked, or the user sent a message: back to the tail.
    public mutating func jumpToBottom() -> Decision {
        isFollowing = true
        unseenCount = 0
        return .scrollToBottom
    }
}
