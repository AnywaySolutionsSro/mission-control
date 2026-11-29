import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// C3: the table of control requests waiting for an answer.
@Suite(.timeLimit(.minutes(1)))
struct ControlCorrelatorTests {
    private typealias Reply = ControlCorrelator.Reply
    private let t0 = MapperHarness.t0

    /// A correlator the test's tasks share.
    private actor Box {
        var correlator = ControlCorrelator()

        func open(_ id: String, name: String = "set_model", deadline: Date) -> Bool {
            correlator.open(id, name: name, deadline: deadline)
        }

        func wait(_ id: String) async -> Reply {
            await withCheckedContinuation { correlator.await(id, $0) }
        }

        func resolve(_ id: String, _ reply: Reply) -> Bool { correlator.resolve(id, reply) }
        func expire(at now: Date) -> Int { correlator.expire(at: now) }
        func failAll(_ failure: AgentFailure) { correlator.failAll(failure) }
        func discard(_ id: String) { correlator.discard(id) }
        var count: Int { correlator.count }
        var isEmpty: Bool { correlator.isEmpty }
        var waiters: Int { correlator.waiters }
    }

    @Test func idsAreDistinctAndOctopodsOwn() {
        var correlator = ControlCorrelator()
        let ids = (0..<1_000).map { _ in correlator.next() }
        #expect(Set(ids).count == 1_000)
        #expect(ids.allSatisfy { $0.hasPrefix("octopod_") })
        #expect(ids.first == "octopod_1")
    }

    @Test func anAnswerReachesTheWaiterWhicheverComesFirst() async {
        let box = Box()
        #expect(await box.open("a", deadline: t0 + 30))
        let waiting = Task { await box.wait("a") }
        await SessionHarness.eventually("the waiter") { await box.waiters == 1 }
        #expect(await box.resolve("a", .success("late")))
        #expect(await waiting.value == .success("late"))
        // The answer first, while the request's line is still being written.
        #expect(await box.open("b", deadline: t0 + 30))
        #expect(await box.resolve("b", .success("early")))
        #expect(await box.wait("b") == .success("early"))
        #expect(await box.isEmpty)
    }

    @Test func theFirstAnswerStandsAndAnUnknownIdIsNobodys() async {
        let box = Box()
        #expect(await box.open("a", deadline: t0 + 30))
        #expect(await box.resolve("a", .success(1)))
        #expect(await !box.resolve("a", .success(2)))
        #expect(await !box.resolve("never-opened", .success(3)))
        #expect(await !box.resolve("", .success(3)))
        #expect(await box.wait("a") == .success(1))
        #expect(await !box.resolve("a", .success(4)))
        #expect(await box.wait("never-opened") == .failure(.notRunning))
    }

    @Test func aRequestExpiresAtItsDeadlineNotBefore() async {
        let box = Box()
        #expect(await box.open("soon", name: "interrupt", deadline: t0 + 5))
        #expect(await box.open("later", deadline: t0 + 30))
        #expect(await box.expire(at: t0 + 4.999) == 0)
        #expect(await box.expire(at: t0 + 5) == 1)
        #expect(await box.wait("soon") == .failure(.timedOut("interrupt")))
        // An expired request is not expired again, and a late answer to it is nobody's.
        #expect(await box.expire(at: t0 + 6) == 0)
        #expect(await !box.resolve("soon", .success(1)))
        #expect(await box.count == 1)
        #expect(await box.expire(at: .distantFuture) == 1)
        #expect(await box.wait("later") == .failure(.timedOut("set_model")))
    }

    @Test func failingAllFailsWaitersAndThoseStillWriting() async {
        let box = Box()
        #expect(await box.open("waiting", deadline: t0 + 30))
        #expect(await box.open("writing", deadline: t0 + 30))
        #expect(await box.open("answered", deadline: t0 + 30))
        #expect(await box.resolve("answered", .success("kept")))
        let waiting = Task { await box.wait("waiting") }
        await SessionHarness.eventually("the waiter") { await box.waiters == 1 }
        await box.failAll(.apiKeyInUse)
        #expect(await waiting.value == .failure(.apiKeyInUse))
        #expect(await box.wait("writing") == .failure(.apiKeyInUse))
        #expect(await box.wait("answered") == .success("kept"))
        #expect(await box.isEmpty)
    }

    @Test func noMoreThanTheBoundAreOpenAtOnce() async {
        let box = Box()
        for index in 0..<ControlCorrelator.maxPending {
            #expect(await box.open("r\(index)", deadline: t0 + 30))
        }
        #expect(await !box.open("one-more", deadline: t0 + 30))
        #expect(await box.count == ControlCorrelator.maxPending)
        await box.discard("r0")
        #expect(await box.open("one-more", deadline: t0 + 30))
        #expect(await box.wait("r0") == .failure(.notRunning))
    }
}
