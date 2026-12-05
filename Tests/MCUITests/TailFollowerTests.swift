import CoreGraphics
import Testing
@testable import MCUI

struct TailFollowerTests {
    /// (following before, near bottom, user interacting, new rows) → decision, following after.
    static let receiving: [(Bool, Bool, Bool, Int, TailFollower.Decision, Bool)] = [
        (true, true, false, 3, .scrollToBottom, true),
        (true, false, false, 3, .scrollToBottom, true),   // a row grew: still following
        (true, true, true, 3, .showNew(3), true),         // never yank a list the user holds
        (false, false, false, 2, .showNew(2), false),
        (false, true, false, 2, .scrollToBottom, true),   // back at the bottom on their own
        (false, false, true, 2, .showNew(2), false),
        (true, false, false, 0, .stay, true),
        (false, false, false, 0, .stay, false),
    ]

    @Test(arguments: receiving)
    func receivedDecides(_ row: (Bool, Bool, Bool, Int, TailFollower.Decision, Bool)) {
        let (following, nearBottom, interacting, count, decision, after) = row
        var follower = TailFollower()
        if !following {
            follower.scrolled(isNearBottom: false, userInteracting: true)
        }
        #expect(follower.received(newCount: count, isNearBottom: nearBottom, userInteracting: interacting) == decision)
        #expect(follower.isFollowing == after)
    }

    @Test func onlyTheUserLeavesTheTail() {
        var follower = TailFollower()
        follower.scrolled(isNearBottom: false, userInteracting: false)
        #expect(follower.isFollowing)
        follower.scrolled(isNearBottom: false, userInteracting: true)
        #expect(!follower.isFollowing)
    }

    @Test func unseenRowsAddUpUntilBackAtTheBottom() {
        var follower = TailFollower()
        follower.scrolled(isNearBottom: false, userInteracting: true)
        #expect(follower.received(newCount: 2, isNearBottom: false, userInteracting: false) == .showNew(2))
        #expect(follower.received(newCount: 3, isNearBottom: false, userInteracting: false) == .showNew(5))
        #expect(follower.unseenCount == 5)
        follower.scrolled(isNearBottom: true, userInteracting: true)
        #expect(follower.isFollowing)
        #expect(follower.unseenCount == 0)
    }

    @Test func jumpingToTheBottomReArmsFollowing() {
        var follower = TailFollower()
        follower.scrolled(isNearBottom: false, userInteracting: true)
        _ = follower.received(newCount: 4, isNearBottom: false, userInteracting: false)
        #expect(follower.jumpToBottom() == .scrollToBottom)
        #expect(follower.isFollowing && follower.unseenCount == 0)
        #expect(follower == TailFollower())
    }
}

/// Follow-tail by distance and growth (spec §8a.5).
struct TailFollowerMotionTests {
    var reading: TailFollower { TailFollower().scrolled(distanceFromBottom: 600, byUser: true) }

    /// Reading history with `count` rows arrived unseen.
    static func behind(by count: Int) -> TailFollower {
        var follower = TailFollower().scrolled(distanceFromBottom: 600, byUser: true)
        _ = follower.received(newCount: count, isNearBottom: false, userInteracting: false)
        return follower
    }

    @Test func aReaderIsNeverPulledDown() {
        let (after, scroll) = reading.contentGrew(by: 120, aboveViewport: false)
        #expect(scroll == .none)
        #expect(after.showsJumpToLatest)
        #expect(!TailFollower().showsJumpToLatest)
    }

    @Test func followingResumesOnlyNearTheBottom() {
        #expect(TailFollower().scrolled(distanceFromBottom: 41, byUser: true).isFollowing == false)
        #expect(TailFollower().scrolled(distanceFromBottom: 39, byUser: true).isFollowing)
        #expect(TailFollower().scrolled(distanceFromBottom: 40, byUser: true).isFollowing)
        #expect(TailFollower().contentGrew(by: 30, aboveViewport: false).scroll == .followToBottom)
        #expect(reading.scrolled(distanceFromBottom: 10, byUser: true).isFollowing)
        #expect(TailFollower.followDistance == 40)
    }

    @Test func onlyTheUserStopsFollowing() {
        #expect(TailFollower().scrolled(distanceFromBottom: 600, byUser: false).isFollowing)
        // A row growing under a reader never brings them back on its own.
        #expect(!reading.scrolled(distanceFromBottom: 600, byUser: false).isFollowing)
    }

    @Test func olderRowsLoadingAboveKeepTheReadLineStill() {
        #expect(reading.contentGrew(by: 900, aboveViewport: true).scroll == .offsetWithoutAnimation(900))
        #expect(TailFollower().contentGrew(by: 900, aboveViewport: true).scroll == .offsetWithoutAnimation(900))
        #expect(reading.contentGrew(by: 900, aboveViewport: true).0 == reading)
    }

    @Test(arguments: [CGFloat.nan, .infinity, -.infinity, 0, -50])
    func nothingGrownMovesNothing(_ delta: CGFloat) {
        #expect(TailFollower().contentGrew(by: delta, aboveViewport: false).scroll == .none)
        #expect(reading.contentGrew(by: delta, aboveViewport: true).scroll == .none)
    }

    @Test func extremeDistancesNeverTrap() {
        #expect(!TailFollower().scrolled(distanceFromBottom: .nan, byUser: true).isFollowing)
        #expect(!TailFollower().scrolled(distanceFromBottom: .infinity, byUser: true).isFollowing)
        // A bounce past the bottom is at the bottom.
        #expect(reading.scrolled(distanceFromBottom: -.infinity, byUser: true).isFollowing)
        #expect(reading.scrolled(distanceFromBottom: -30, byUser: true).isFollowing)
        #expect(TailFollowLogic.distanceFromBottom(offsetY: 560, containerHeight: 400, contentHeight: 1_000) == 40)
    }
}
