import Foundation
import MCProtocol
import Testing
@testable import MCHost

@Suite struct RPCCorrelatorTests {
    typealias Reply = RPCCorrelator.Reply

    private static let t0 = CodexMapping.t0

    /// Holds a correlator so a waiter can be registered from inside a continuation.
    private actor Box {
        var correlator = RPCCorrelator()

        func open(_ id: Int64, name: String = "model/list", deadline: Date = t0.addingTimeInterval(30)) -> Bool {
            correlator.open(id, name: name, deadline: deadline)
        }

        func wait(_ id: Int64) async -> Reply {
            await withCheckedContinuation { correlator.await(id, $0) }
        }

        func resolve(_ id: Int64, _ reply: Reply) -> String? { correlator.resolve(id, reply) }
        func expire(at now: Date) -> Int { correlator.expire(at: now) }
        func failAll(_ failure: AgentFailure) { correlator.failAll(failure) }
        func discard(_ id: Int64) { correlator.discard(id) }
        var count: Int { correlator.count }
        var isEmpty: Bool { correlator.isEmpty }
    }

    @Test func idsCountUpFromOne() {
        var correlator = RPCCorrelator()
        #expect((0..<3).map { _ in correlator.next() } == [1, 2, 3])
    }

    @Test func anAnswerThatCameFirstIsKeptForTheCaller() async {
        let box = Box()
        #expect(await box.open(1))
        #expect(await box.resolve(1, .result(["ok": true])) == "model/list")
        #expect(await box.count == 1)
        #expect(await box.wait(1) == .result(["ok": true]))
        #expect(await box.isEmpty)
    }

    @Test func aWaitingCallerGetsTheAnswerWhenItComes() async {
        let box = Box()
        #expect(await box.open(1, name: "turn/start"))
        async let reply = box.wait(1)
        #expect(await codexEventually { await box.resolve(1, .error(code: -32_600, message: "no")) == "turn/start" })
        #expect(await reply == .error(code: -32_600, message: "no"))
        #expect(await box.isEmpty)
    }

    @Test func theFirstAnswerStandsAndAnUnknownIdIsNoAnswer() async {
        let box = Box()
        #expect(await box.open(1))
        #expect(await box.resolve(2, .result(.null)) == nil)
        #expect(await box.resolve(1, .result("first")) != nil)
        #expect(await box.resolve(1, .result("second")) == nil)
        #expect(await box.wait(1) == .result("first"))
        // Waiting for a request that is not open ends at once.
        #expect(await box.wait(1) == .failed(.notRunning))
        #expect(await box.wait(7) == .failed(.notRunning))
    }

    @Test func aRequestPastItsDeadlineTimesOutWithItsMethod() async {
        let box = Box()
        #expect(await box.open(1, name: "thread/start", deadline: Self.t0.addingTimeInterval(30)))
        #expect(await box.open(2, name: "model/list", deadline: Self.t0.addingTimeInterval(60)))
        #expect(await box.open(3, name: "skills/list", deadline: Self.t0.addingTimeInterval(10)))
        #expect(await box.resolve(3, .result(.null)) != nil)
        #expect(await box.expire(at: Self.t0.addingTimeInterval(29.999)) == 0)
        // At the deadline, not after it. One that was answered is not late.
        #expect(await box.expire(at: Self.t0.addingTimeInterval(30)) == 1)
        #expect(await box.wait(1) == .failed(.timedOut("thread/start")))
        #expect(await box.wait(3) == .result(.null))
        #expect(await box.expire(at: Self.t0.addingTimeInterval(30)) == 0)
        #expect(await box.expire(at: .distantFuture) == 1)
        #expect(await box.wait(2) == .failed(.timedOut("model/list")))
        #expect(await box.isEmpty)
    }

    @Test func everyOpenRequestFailsWhenTheProcessIsGone() async {
        let box = Box()
        #expect(await box.open(1)); #expect(await box.open(2)); #expect(await box.open(3))
        #expect(await box.resolve(2, .result("kept")) != nil)
        async let waiting = box.wait(1)
        #expect(await codexEventually { await box.count == 3 })
        await box.failAll(.apiKeyInUse)
        #expect(await waiting == .failed(.apiKeyInUse))
        #expect(await box.wait(2) == .result("kept"))
        #expect(await box.wait(3) == .failed(.apiKeyInUse))
        #expect(await box.isEmpty)
    }

    @Test func onlySoManyRequestsAreOpenAndADiscardedOneMakesRoom() async {
        let box = Box()
        for id in 1...Int64(RPCCorrelator.maxPending) { #expect(await box.open(id)) }
        #expect(await box.open(1_000) == false)
        #expect(await box.count == RPCCorrelator.maxPending)
        await box.discard(5)
        #expect(await box.open(1_000))
        #expect(await box.wait(5) == .failed(.notRunning))
    }
}
