import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// X2: Codex's rate-limit snapshot and token usage as `AgentLimits` and `SessionMetrics`.
struct CodexUsageTests {
    let now = CodexMapping.t0

    @Test func aSnapshotBecomesItsWindows() throws {
        let resets = now.timeIntervalSince1970 + 3_600
        let snapshot: JSONValue = [
            "primary": ["usedPercent": 44, "windowDurationMins": 300, "resetsAt": JSONValue.number(resets)],
            "secondary": ["usedPercent": 12, "windowDurationMins": 10_080, "resetsAt": JSONValue.null],
            "planType": "prolite",
        ]
        let limits = try #require(CodexUsage.limits(snapshot, at: now))
        #expect(limits.windows == [
            UsageWindow(usedPercent: 44, resetsAt: Date(timeIntervalSince1970: resets), windowMinutes: 300, observedAt: now),
            UsageWindow(usedPercent: 12, resetsAt: nil, windowMinutes: 10_080, observedAt: now),
        ])
        #expect(!limits.rejected)
        #expect(limits.observedAt == now)
    }

    @Test func contextIsTheLastTurnOverTheWindow() {
        let usage: JSONValue = ["last": ["totalTokens": 68_000], "total": ["totalTokens": 900_000], "modelContextWindow": 272_000]
        #expect(CodexUsage.metrics(tokenUsage: usage, model: "gpt-6.2-astra")
            == SessionMetrics(model: "gpt-6.2-astra", contextUsedPercent: 25, costUSD: nil))
    }

    @Test func aReachedLimitOrAFullWindowRejects() {
        #expect(CodexUsage.limits(["primary": ["usedPercent": 100]], at: now)?.rejected == true)
        #expect(CodexUsage.limits(["primary": ["usedPercent": 99]], at: now)?.rejected == false)
        // Reached, with no window to show: still worth saying.
        #expect(CodexUsage.limits(["rateLimitReachedType": "workspace_member_usage_limit_reached"], at: now)
            == AgentLimits(windows: [], rejected: true, observedAt: now))
        #expect(CodexUsage.limits(["rateLimitReachedType": .null, "primary": .null], at: now) == nil)
        #expect(CodexUsage.limits([:], at: now) == nil)
        #expect(CodexUsage.limits("nothing", at: now) == nil)
    }

    @Test func numbersNoWindowCanHaveAreLeftOut() {
        func window(_ value: JSONValue) -> UsageWindow? { CodexUsage.limits(["secondary": value], at: now)?.windows.first }
        #expect(window(["usedPercent": 250])?.usedPercent == 100)
        #expect(window(["usedPercent": -1]) == nil)
        #expect(window(["usedPercent": .number(.nan)]) == nil)
        #expect(window(["usedPercent": .number(.infinity)]) == nil)
        #expect(window(["usedPercent": "44"]) == nil)
        #expect(window("44") == nil)
        // A reset in year 5000, at zero or below, or not a number: no reset time.
        for reset: JSONValue in [95_617_584_000, 0, -5, .number(.infinity), .number(.nan), "soon", .number(1e300)] {
            #expect(window(["usedPercent": 5, "resetsAt": reset]) == UsageWindow(usedPercent: 5, resetsAt: nil, windowMinutes: nil, observedAt: now), "\(reset)")
        }
        let edge = now.timeIntervalSince1970 + CodexUsage.maxResetAhead
        #expect(window(["usedPercent": 5, "resetsAt": .number(edge)])?.resetsAt == Date(timeIntervalSince1970: edge))
        // A window length that is not a count of minutes is left out.
        #expect(window(["usedPercent": 5, "windowDurationMins": 1.5])?.windowMinutes == nil)
        #expect(window(["usedPercent": 5, "windowDurationMins": 1e300])?.windowMinutes == nil)
        #expect(window(["usedPercent": 5, "windowDurationMins": -3])?.windowMinutes == nil)
    }

    @Test func metricsNeedBothNumbers() {
        func percent(_ last: JSONValue, _ window: JSONValue) -> Double? {
            CodexUsage.metrics(tokenUsage: ["last": ["totalTokens": last], "modelContextWindow": window], model: nil)?.contextUsedPercent
        }
        #expect(percent(0, 272_000) == 0)
        #expect(percent(500_000, 272_000) == 100)
        #expect(percent(1, 0) == nil)
        #expect(percent(1, -5) == nil)
        #expect(percent(-1, 272_000) == nil)
        #expect(percent(1, .null) == nil)
        #expect(percent("1", 272_000) == nil)
        #expect(percent(.number(.infinity), .number(.infinity)) == nil)
        #expect(percent(.number(.nan), 272_000) == nil)
        #expect(percent(.number(.infinity), 272_000) == nil)
        #expect(CodexUsage.metrics(tokenUsage: [:], model: nil) == nil)
        #expect(CodexUsage.metrics(tokenUsage: "x", model: nil) == nil)
    }
}
