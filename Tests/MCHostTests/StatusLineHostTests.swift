import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

private final class Lines: Sendable {
    private let lines = Mutex<[String]>([])
    var all: [String] { lines.withLock { $0 } }
    func append(_ line: String) { lines.withLock { $0.append(line) } }
}

private func status(_ h: EngineHarness, _ report: StatusReport, session: String = "s-1") async {
    _ = await h.engine.handleHook(h.event(.statusLine, session: session, payload: report.payload.objectMembers))
}

private extension JSONValue {
    var objectMembers: [String: JSONValue] {
        if case .object(let members) = self { return members }
        return [:]
    }
}

private extension HostEvent {
    var usageValue: SubscriptionUsage? {
        if case .usage(let usage) = self { return usage }
        return nil
    }
}

/// The harness clock's "now" is 1_800_000_000.
private let now = 1_800_000_000.0

private let limits = StatusReport(
    model: "Opus 5.5", contextUsedPercent: 42.44, costUSD: 1.2345,
    fiveHourPercent: 23.56, fiveHourResetsAt: now + 3_600, sevenDayPercent: 41, sevenDayResetsAt: now + 400_000)

@Suite struct StatusLineSessionTests {
    @Test func theSessionKeepsTheModelContextAndCost() async throws {
        try await withHarness { h in
            let before = try h.addSession(status: .working)
            let recorder = await h.subscribe()
            await status(h, limits)
            let stored = try #require(try h.session())
            #expect(stored.model == "Opus 5.5")
            #expect(stored.contextUsedPercent == 42.4)
            #expect(stored.costUSD == 1.23)
            #expect(stored.status == .working)
            #expect(stored.lastActivity == before.lastActivity)
            #expect(await recorder.waitFor { $0.contains { $0.updatedSession == stored } })
        }
    }

    @Test func repeatsAreNotStoredOrBroadcast() async throws {
        try await withHarness { h in
            try h.addSession()
            await status(h, limits)
            let count = try storedEventCount(h.store)
            // Rounds to the same stored values.
            await status(h, StatusReport(
                model: "Opus 5.5", contextUsedPercent: 42.36, costUSD: 1.229, fiveHourPercent: 23.55,
                fiveHourResetsAt: now + 3_600, sevenDayPercent: 41.04, sevenDayResetsAt: now + 400_000))
            #expect(try storedEventCount(h.store) == count)
        }
    }

    @Test(arguments: [
        StatusReport(model: "Sonnet 5", contextUsedPercent: 42.4, costUSD: 1.23),
        StatusReport(model: "Opus 5.5", contextUsedPercent: 50, costUSD: 1.23),
        StatusReport(model: "Opus 5.5", contextUsedPercent: 42.4, costUSD: 2),
        StatusReport(),
    ])
    func anyChangeIsStored(_ next: StatusReport) async throws {
        try await withHarness { h in
            try h.addSession()
            await status(h, limits)
            await status(h, next)
            let stored = try #require(try h.session())
            #expect(stored.model == next.model)
            #expect(stored.contextUsedPercent == next.contextUsedPercent)
            #expect(stored.costUSD == next.costUSD)
        }
    }

    @Test func statusChangesKeepTheStatusLineValues() async throws {
        try await withHarness { h in
            try h.addSession()
            await status(h, limits)
            _ = await h.engine.handleHook(h.event(.stop))
            let idle = try #require(try h.session())
            #expect(idle.status == .idle)
            #expect(idle.model == "Opus 5.5")
        }
    }

    @Test func aStoreFailureIsLoggedAndSkipsTheLimits() async throws {
        let lines = Lines()
        let h = try EngineHarness(log: { lines.append($0) })
        defer { h.cleanup() }
        try h.addSession()
        try h.breakUpdates("sessions")
        await status(h, limits)
        #expect(lines.all.contains { $0.hasPrefix("host: storing a session's status line failed") })
        #expect(await h.engine.usage == nil)
    }
}

@Suite struct SubscriptionUsageHostTests {
    @Test func limitsAreBroadcastOnceUntilTheyChange() async throws {
        try await withHarness { h in
            try h.addSession()
            let recorder = await h.subscribe()
            await status(h, limits)
            let expected = SubscriptionUsage(
                fiveHourPercent: 23.6, fiveHourResetsAt: Date(timeIntervalSince1970: now + 3_600),
                sevenDayPercent: 41, sevenDayResetsAt: Date(timeIntervalSince1970: now + 400_000),
                observedAt: h.clock.now)
            #expect(await recorder.waitFor { $0.contains { $0.usageValue == expected } })

            h.clock.advance(by: 30)
            await status(h, limits)
            #expect(await h.engine.usage?.observedAt == h.clock.now)
            await status(h, StatusReport(
                model: "Opus 5.5", contextUsedPercent: 42.44, costUSD: 1.2345, fiveHourPercent: 30,
                fiveHourResetsAt: now + 3_600, sevenDayPercent: 41, sevenDayResetsAt: now + 400_000))
            #expect(await recorder.waitFor { $0.contains { $0.usageValue?.fiveHourPercent == 30 } })
            #expect(recorder.events.compactMap(\.usageValue).count == 2)
        }
    }

    @Test func aNewSubscriberGetsTheLimitsAfterTheSnapshot() async throws {
        try await withHarness { h in
            try h.addSession()
            await status(h, limits)
            let recorder = await h.subscribe()
            #expect(await recorder.waitFor { $0.count == 2 })
            #expect(recorder.events.first?.isSnapshot == true)
            #expect(recorder.events.last?.usageValue?.sevenDayPercent == 41)
        }
    }

    @Test func noLimitsAtAllSaysNothing() async throws {
        try await withHarness { h in
            try h.addSession()
            await status(h, StatusReport(model: "Opus", fiveHourResetsAt: now + 60, sevenDayResetsAt: now + 60))
            #expect(await h.engine.usage == nil)
            let recorder = await h.subscribe()
            #expect(await recorder.waitFor { !$0.isEmpty })
            #expect(recorder.events.count == 1)
        }
    }

    @Test func eitherWindowIsEnough() async throws {
        try await withHarness { h in
            try h.addSession()
            await status(h, StatusReport(sevenDayPercent: 5))
            #expect(await h.engine.usage?.sevenDayPercent == 5)
            #expect(await h.engine.usage?.fiveHourPercent == nil)
        }
    }

    @Test(arguments: [now - 86_401, now + 31 * 86_400 + 1])
    func implausibleResetTimesAreDropped(_ resetsAt: Double) async throws {
        try await withHarness { h in
            try h.addSession()
            await status(h, StatusReport(fiveHourPercent: 1, fiveHourResetsAt: resetsAt))
            #expect(await h.engine.usage?.fiveHourResetsAt == nil)
            #expect(await h.engine.usage?.fiveHourPercent == 1)
        }
    }

    @Test func resetTimesAtTheEdgesAreKept() {
        let date = Date(timeIntervalSince1970: now)
        #expect(HostEngine.resetDate(now - 86_400, now: date) != nil)
        #expect(HostEngine.resetDate(now + 31 * 86_400, now: date) != nil)
        #expect(HostEngine.resetDate(nil, now: date) == nil)
    }

    @Test func aFailedBroadcastIsLogged() async throws {
        let lines = Lines()
        let h = try EngineHarness(log: { lines.append($0) })
        defer { h.cleanup() }
        try h.addSession()
        try h.breakTable("events")
        // No session values: only the limits need announcing.
        await status(h, StatusReport(fiveHourPercent: 10))
        #expect(lines.all.contains { $0.hasPrefix("host: announcing subscription usage failed") })
        #expect(await h.engine.usage?.fiveHourPercent == 10)
    }
}

@Suite struct StatusLineStoreTests {
    @Test func theStatusLineColumnsRoundTrip() throws {
        let store = try Store(path: ":memory:")
        let session = SessionInfo(
            id: "s", name: "n", projectPath: "/p", status: .idle, lastActivity: Date(timeIntervalSince1970: now),
            task: nil, model: "Opus", contextUsedPercent: 12.5, costUSD: 0.5)
        try store.upsert(session)
        #expect(try store.sessions() == [session])
        let cleared = session.with(model: nil, contextUsedPercent: nil, costUSD: nil)
        try store.upsert(cleared)
        #expect(try store.sessions() == [cleared])
    }
}
