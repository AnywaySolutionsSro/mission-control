import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// C2: subscription windows from `rate_limit_event`, and a turn's numbers from its `result`.
struct ClaudeUsageTests {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    static let day: TimeInterval = 86_400

    static func event(
        _ kind: String? = "five_hour", status: String = "allowed", utilization: Double? = 0.44, resetsAt: Date? = nil,
        overage: Bool = false
    ) -> ClaudeRateLimit {
        ClaudeRateLimit(status: status, kind: kind, utilization: utilization, resetsAt: resetsAt, isUsingOverage: overage)
    }

    func window(_ percent: Double, minutes: Int? = 300, resetsAt: Date? = nil, at: Date? = nil) throws -> UsageWindow {
        try #require(UsageWindow(usedPercent: percent, resetsAt: resetsAt, windowMinutes: minutes, observedAt: at ?? t0))
    }

    func result(_ members: String) throws -> ClaudeResult {
        guard case .result(let result)? = ClaudeInbound.decode(Data(#"{"type":"result","subtype":"success",\#(members)}"#.utf8))
        else { throw CancellationError() }
        return result
    }

    // MARK: Limits

    @Test func limitsUseTheWindowTheEventNames() throws {
        let hours = ClaudeUsage.limits(Self.event(resetsAt: t0 + 600), previous: nil, at: t0)
        #expect(hours == AgentLimits(windows: [try window(44, resetsAt: t0 + 600)], rejected: false, observedAt: t0))
        let week = ClaudeUsage.limits(Self.event("seven_day", utilization: 0.9), previous: nil, at: t0)
        #expect(week.windows == [try window(90, minutes: 10_080)])
    }

    @Test func theRecordedEventIsTheWeeklyWindow() throws {
        let line = try #require(ClaudeFixtures.lines("claude/lines-tasks").last)
        guard case .rateLimit(let event)? = ClaudeInbound.decode(line) else { Issue.record("not a limit"); return }
        let now = Date(timeIntervalSince1970: 1_796_000_000)
        let limits = ClaudeUsage.limits(event, previous: nil, at: now)
        let reset = Date(timeIntervalSince1970: 1_796_446_800)
        #expect(limits.windows == [try window(44, minutes: 10_080, resetsAt: reset, at: now)])
        #expect(!limits.rejected)
    }

    @Test func aResetThatCannotBeRightIsDropped() throws {
        let month = ClaudeUsage.maxResetAhead
        #expect(month == 31 * Self.day)
        for (reset, kept) in [(t0 + month, true), (t0 + month + 1, false), (t0, false), (t0 - 60, false), (t0 + 1, true)] {
            let limits = ClaudeUsage.limits(Self.event(resetsAt: reset), previous: nil, at: t0)
            #expect(limits.windows == [try window(44, resetsAt: kept ? reset : nil)])
        }
    }

    @Test func aNewReadingReplacesItsWindowAndKeepsTheOthers() throws {
        let old = AgentLimits(
            windows: [try window(10, minutes: 10_080), try window(20), try window(5, minutes: nil)], rejected: true,
            observedAt: t0 - 60)
        let limits = ClaudeUsage.limits(Self.event(utilization: 0.5), previous: old, at: t0)
        #expect(limits == AgentLimits(
            windows: [try window(5, minutes: nil), try window(50), try window(10, minutes: 10_080)], rejected: false,
            observedAt: t0))
    }

    @Test func aWindowOctopodDoesNotKnowChangesNoWindow() throws {
        let old = AgentLimits(windows: [try window(20)], rejected: false, observedAt: t0 - 60)
        for event in [Self.event("seven_day_opus"), Self.event(nil), Self.event(utilization: nil), Self.event(utilization: -0.1)] {
            #expect(ClaudeUsage.limits(event, previous: old, at: t0) == AgentLimits(windows: old.windows, rejected: false, observedAt: t0))
        }
        #expect(ClaudeUsage.limits(Self.event(nil), previous: nil, at: t0).windows.isEmpty)
    }

    @Test func aRejectedWindowIsFull() throws {
        let rejected = ClaudeUsage.limits(Self.event(status: "rejected", utilization: nil), previous: nil, at: t0)
        #expect(rejected == AgentLimits(windows: [try window(100)], rejected: true, observedAt: t0))
        // Overage keeps turns going: nothing is refused.
        #expect(!ClaudeUsage.limits(Self.event(status: "rejected", overage: true), previous: nil, at: t0).rejected)
        // More than all of it is all of it.
        #expect(ClaudeUsage.limits(Self.event(utilization: 1.7), previous: nil, at: t0).windows == [try window(100)])
    }

    // MARK: Metrics

    @Test func aResultGivesTheListPriceCost() throws {
        #expect(ClaudeUsage.metrics(try result(#""total_cost_usd":0.25"#), model: "claude-opus-5-5")
            == SessionMetrics(model: "claude-opus-5-5", contextUsedPercent: nil, costUSD: 0.25))
        #expect(ClaudeUsage.metrics(try result(#""is_error":false"#), model: nil)
            == SessionMetrics(model: nil, contextUsedPercent: nil, costUSD: nil))
        #expect(ClaudeUsage.metrics(try result(#""total_cost_usd":-3"#), model: nil).costUSD == nil)
        #expect(ClaudeUsage.metrics(try result(#""total_cost_usd":1e300"#), model: nil).costUSD == ClaudeUsage.maxCostUSD)
    }

    @Test func theContextIsNotGuessedFromSessionTotals() throws {
        // `modelUsage` adds up every request of the session, so it is not the context in use.
        let line = try #require(ClaudeFixtures.lines("claude/lines-basic").last)
        guard case .result(let result)? = ClaudeInbound.decode(line) else { Issue.record("not a result"); return }
        #expect(result.modelUsage.first?.contextWindow == 1_000_000)
        #expect(ClaudeUsage.metrics(result, model: "claude-haiku-5-5").contextUsedPercent == nil)
    }
}
