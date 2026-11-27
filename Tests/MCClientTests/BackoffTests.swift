import Testing
@testable import MCClient

@Suite struct BackoffTests {
    @Test func defaultDelaysAreOneTwoFourEightFifteenThirtySeconds() {
        let seconds: [Duration] = [1, 2, 4, 8, 15, 30].map { .seconds($0) }
        #expect(Backoff.default.delays == seconds)
        #expect((1...8).map(Backoff.default.delay(forAttempt:))
            == seconds + [.seconds(30), .seconds(30)])
    }

    @Test func attemptsBelowOneUseTheFirstDelay() {
        #expect(Backoff.default.delay(forAttempt: 0) == .seconds(1))
        #expect(Backoff.default.delay(forAttempt: -5) == .seconds(1))
    }

    @Test func refusesEmptyOrNonPositiveDelays() {
        #expect(Backoff(delays: []) == nil)
        #expect(Backoff(delays: [.seconds(1), .zero]) == nil)
        #expect(Backoff(delays: [.seconds(-1)]) == nil)
        #expect(Backoff(delays: [.milliseconds(5)])?.delay(forAttempt: 3) == .milliseconds(5))
    }
}
