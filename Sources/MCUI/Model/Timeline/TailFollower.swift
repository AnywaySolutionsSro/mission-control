/// Whether the conversation list sticks to its newest row. Pure, so the scroll rules are
/// unit-tested; the list feeds it scroll geometry and new batches, and does what it says.
///
/// - Only the user moves the list off the tail: geometry changes while the user is not
///   interacting (our own `scrollTo`, a row growing) never stop following.
/// - While following, new rows scroll to the bottom; otherwise they are counted for the
///   "↓ N new" capsule, until the list is back at the bottom or the capsule is clicked.
public struct TailFollower: Equatable, Sendable {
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
