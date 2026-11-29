import Testing
@testable import MCClient

@Suite struct BackoffTests {
    /// Fast first retries: a Studio that is back is found within 3 s. After ten failures
    /// in a row it is taken to be away, and an attempt is made every 20 s.
    @Test func defaultDelaysStartFastThenSlowDownAfterTenFailures() {
        let delays: [Duration] = [250, 500, 1_000, 2_000, 3_000].map { .milliseconds($0) }
        #expect(Backoff.default.delays == delays)
        #expect((1...10).map(Backoff.default.delay(forAttempt:))
            == delays + Array(repeating: .seconds(3), count: 5))
        #expect((11...13).map(Backoff.default.delay(forAttempt:)) == Array(repeating: .seconds(20), count: 3))
        #expect(Backoff.default.slowAfter == 10)
        #expect((15...30).contains(Backoff.default.slowDelay / .seconds(1)))
        // The fast phase lasts about half a minute.
        let fast = (1...10).map(Backoff.default.delay(forAttempt:)).reduce(Duration.zero, +)
        #expect(fast == .milliseconds(21_750))
    }

    @Test func attemptsBelowOneUseTheFirstDelay() {
        #expect(Backoff.default.delay(forAttempt: 0) == .milliseconds(250))
        #expect(Backoff.default.delay(forAttempt: -5) == .milliseconds(250))
    }

    @Test func refusesEmptyOrNonPositiveDelays() {
        #expect(Backoff(delays: []) == nil)
        #expect(Backoff(delays: [.seconds(1), .zero]) == nil)
        #expect(Backoff(delays: [.seconds(-1)]) == nil)
        #expect(Backoff(delays: [.seconds(1)], slowAfter: 3, slowDelay: .zero) == nil)
        // Without a slow delay the last delay repeats for good.
        #expect(Backoff(delays: [.milliseconds(5)])?.delay(forAttempt: 3_000) == .milliseconds(5))
        let slowing = Backoff(delays: [.seconds(1)], slowAfter: 2, slowDelay: .seconds(9))
        #expect((1...4).map { slowing?.delay(forAttempt: $0) } == [.seconds(1), .seconds(1), .seconds(9), .seconds(9)])
    }
}
