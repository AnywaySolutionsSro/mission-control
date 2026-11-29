import SwiftUI

/// What the conversation list needs from whoever decides follow-tail (the store's
/// `TailFollower`): whether it follows, how many rows arrived unseen, and where to report
/// the user's scrolling. Plain values and callbacks, so the list has no model dependency.
struct TailFollowInput {
    var isFollowing: Bool
    var unseenCount: Int
    /// The user moved the list; `true` when it came to rest near the bottom.
    var onUserScroll: (_ nearBottom: Bool) -> Void
    /// The "↓ N new" pill was clicked: the list jumped to the newest row.
    var onJumpToLatest: () -> Void

    /// Follows the tail and ignores every report (previews, snapshots).
    static var following: TailFollowInput {
        TailFollowInput(isFollowing: true, unseenCount: 0, onUserScroll: { _ in }, onJumpToLatest: {})
    }
}

/// Follow-tail state as a value: follow while the user is at the bottom, count arrivals
/// while they read history, re-arm when they come back or click the pill.
struct TailFollowState: Equatable {
    var isFollowing = true
    var unseenCount = 0

    func userScrolled(nearBottom: Bool) -> TailFollowState {
        TailFollowState(isFollowing: nearBottom, unseenCount: nearBottom ? 0 : unseenCount)
    }

    func rowsArrived(_ count: Int) -> TailFollowState {
        TailFollowState(isFollowing: isFollowing, unseenCount: isFollowing ? 0 : unseenCount + max(0, count))
    }

    func jumpedToLatest() -> TailFollowState {
        TailFollowState(isFollowing: true, unseenCount: 0)
    }
}

/// The list's scroll decisions as pure functions. The rules themselves are `TailFollower`'s.
enum TailFollowLogic {
    static func isNearBottom(_ geometry: ScrollGeometry) -> Bool {
        isNearBottom(
            offsetY: geometry.contentOffset.y,
            containerHeight: geometry.containerSize.height,
            contentHeight: geometry.contentSize.height
        )
    }

    /// Within `TailFollower.followDistance` (40 pt) of the bottom.
    static func isNearBottom(offsetY: CGFloat, containerHeight: CGFloat, contentHeight: CGFloat) -> Bool {
        TailFollower.isNearBottom(distanceFromBottom: distanceFromBottom(
            offsetY: offsetY, containerHeight: containerHeight, contentHeight: contentHeight))
    }

    /// How far the list's bottom edge is above the content's bottom, in points.
    static func distanceFromBottom(offsetY: CGFloat, containerHeight: CGFloat, contentHeight: CGFloat) -> CGFloat {
        contentHeight - (offsetY + containerHeight)
    }

    /// Only the user's own scrolling changes follow-tail; our `scrollTo`, a row growing, or
    /// the bottom anchor re-applying never do.
    static func isUserDriven(_ phase: ScrollPhase) -> Bool {
        switch phase {
        case .tracking, .interacting, .decelerating: true
        case .idle, .animating: false
        }
    }

    /// What changes when the tail does: a new row, or the last tool strip growing.
    struct TailKey: Hashable {
        let count: Int
        let lastId: String?
        let lastCalls: Int
    }

    static func tailKey(_ rows: [TimelineRow]) -> TailKey {
        guard let last = rows.last else { return TailKey(count: 0, lastId: nil, lastCalls: 0) }
        return TailKey(count: rows.count, lastId: last.id, lastCalls: callCount(last))
    }

    static func callCount(_ row: TimelineRow) -> Int {
        switch row {
        // A nested call growing the last strip is new output too.
        case .tools(_, let calls): calls.reduce(calls.count) { $0 + $1.children.count }
        case .user, .assistant, .notice: 0
        }
    }

    /// The floating pill's title.
    static func pillTitle(unseen: Int) -> String {
        unseen > 0 ? "↓ \(unseen) new" : "↓ Latest"
    }

    static func pillAccessibilityLabel(unseen: Int) -> String {
        switch unseen {
        case 0: "Jump to the latest message"
        case 1: "1 new item, jump to the latest"
        default: "\(unseen) new items, jump to the latest"
        }
    }
}
