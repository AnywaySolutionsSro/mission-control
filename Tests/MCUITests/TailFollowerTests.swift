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
