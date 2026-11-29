import Testing
@testable import MCClient

@Suite struct BackoffTests {
    /// Fast first retries and never 30 s: a Studio that is back is found within 3 s.
    @Test func defaultDelaysStartFastAndStayUnderThreeSeconds() {
        let delays: [Duration] = [250, 500, 1_000, 2_000, 3_000].map { .milliseconds($0) }
        #expect(Backoff.default.delays == delays)
        #expect((1...8).map(Backoff.default.delay(forAttempt:))
            == delays + [.seconds(3), .seconds(3), .seconds(3)])
        #expect(Backoff.default.delays.allSatisfy { $0 <= .seconds(3) })
    }

    @Test func attemptsBelowOneUseTheFirstDelay() {
        #expect(Backoff.default.delay(forAttempt: 0) == .milliseconds(250))
        #expect(Backoff.default.delay(forAttempt: -5) == .milliseconds(250))
    }

    @Test func refusesEmptyOrNonPositiveDelays() {
        #expect(Backoff(delays: []) == nil)
        #expect(Backoff(delays: [.seconds(1), .zero]) == nil)
        #expect(Backoff(delays: [.seconds(-1)]) == nil)
        #expect(Backoff(delays: [.milliseconds(5)])?.delay(forAttempt: 3) == .milliseconds(5))
    }
}
