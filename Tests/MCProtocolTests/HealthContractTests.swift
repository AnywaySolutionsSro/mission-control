import Foundation
import Testing
@testable import MCProtocol

struct HealthContractTests {
    static let at = Date(timeIntervalSince1970: 1_800_000_000)

    static let health = StudioHealth(
        sampledAt: at, cpuPercent: 42, memoryUsedBytes: 80 << 30, memoryTotalBytes: 128 << 30, memoryPressure: .warning,
        diskFreeBytes: 100 << 30, diskTotalBytes: 1 << 40, thermal: .fair, uptimeSeconds: 3_600, agentProcessCount: 3,
        sessions: [
            SessionLoad(sessionId: "s-2", name: "mc-b", cpuPercent: 5, rssBytes: 1 << 20, processCount: 2, elapsedSeconds: nil),
            SessionLoad(sessionId: "s-1", name: "mc-a", cpuPercent: 250, rssBytes: 2 << 30, processCount: 9, elapsedSeconds: 90_000),
        ],
        codex: CodexLimits(
            primary: UsageWindow(usedPercent: 36, resetsAt: at, windowMinutes: 10_080, observedAt: at),
            secondary: nil, planType: "prolite"))

    private func roundTrip<T: Codable & Equatable>(_ value: T) throws -> T {
        try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value))
    }

    @Test func messagesRoundTrip() throws {
        #expect(try roundTrip(ServerMessage.health(Self.health)) == .health(Self.health))
        #expect(try roundTrip(ClientMessage.watchHealth) == .watchHealth)
        #expect(try roundTrip(ClientMessage.unwatchHealth) == .unwatchHealth)
        #expect(try roundTrip(StudioHealth(sampledAt: Self.at)) == StudioHealth(sampledAt: Self.at))
    }

    /// A host from before structured sessions counted tmux sessions under another key; it
    /// is still read, and the new key wins when both are there.
    @Test func theOldCountIsStillRead() throws {
        func decoded(_ json: String) throws -> StudioHealth {
            try JSONDecoder().decode(StudioHealth.self, from: Data(json.utf8))
        }
        let at = Self.at.timeIntervalSinceReferenceDate
        let legacy = try decoded(#"{"sampledAt":\#(at),"tmuxSessionCount":4}"#)
        #expect(legacy.agentProcessCount == 4)
        #expect(legacy.countsTmuxSessions)
        let both = try decoded(#"{"sampledAt":\#(at),"tmuxSessionCount":4,"agentProcessCount":2}"#)
        #expect(both.agentProcessCount == 2)
        #expect(!both.countsTmuxSessions)
        #expect(try decoded(#"{"sampledAt":\#(at),"tmuxSessionCount":-9}"#).agentProcessCount == 0)
        let none = try decoded(#"{"sampledAt":\#(at)}"#)
        #expect(none.agentProcessCount == nil)
        #expect(!none.countsTmuxSessions)
        let encoded = String(decoding: try JSONEncoder().encode(Self.health), as: UTF8.self)
        #expect(encoded.contains("\"agentProcessCount\":3"))
        #expect(!encoded.contains("tmuxSessionCount"))
        #expect(!encoded.contains("countsTmuxSessions"))
    }

    @Test func sessionsComeBusiestFirstAndBounded() {
        #expect(Self.health.sessions.map(\.id) == ["s-1", "s-2"])
        let many = (0..<100).map { SessionLoad(sessionId: "s-\($0)", name: "n", cpuPercent: 1, rssBytes: 0, processCount: 1, elapsedSeconds: nil) }
        let bounded = StudioHealth(sampledAt: Self.at, sessions: many)
        #expect(bounded.sessions.count == HealthBounds.maxSessions)
        #expect(bounded.sessions.first?.sessionId == "s-0")
    }

    @Test func hostileNumbersAreBounded() {
        let health = StudioHealth(
            sampledAt: Self.at, cpuPercent: .infinity, memoryUsedBytes: 10, memoryTotalBytes: 5,
            diskFreeBytes: .max, diskTotalBytes: 100, uptimeSeconds: -1, agentProcessCount: -4)
        #expect(health.cpuPercent == nil)
        #expect(health.memoryUsedBytes == 5)
        #expect(health.diskFreeBytes == 100)
        #expect(health.diskTotalBytes == 100)
        #expect(health.uptimeSeconds == nil)
        #expect(health.agentProcessCount == 0)
        #expect(StudioHealth(sampledAt: Self.at, cpuPercent: 250, uptimeSeconds: 1e300).cpuPercent == 100)
        #expect(StudioHealth(sampledAt: Self.at, uptimeSeconds: 1e300).uptimeSeconds == HealthBounds.maxSeconds)
        #expect(StudioHealth(sampledAt: Self.at, memoryUsedBytes: 7).memoryUsedBytes == 7)

        let load = SessionLoad(
            sessionId: String(repeating: "x", count: 500), name: "\u{1B}[31m", cpuPercent: .nan, rssBytes: .max,
            processCount: .max, elapsedSeconds: .infinity)
        #expect(load.sessionId.count == HealthBounds.maxNameLength)
        #expect(!load.name.contains("\u{1B}"))
        #expect(load.cpuPercent == 0)
        #expect(load.rssBytes == HealthBounds.maxBytes)
        #expect(load.processCount == HealthBounds.maxCount)
        #expect(load.elapsedSeconds == nil)
        #expect(SessionLoad(sessionId: "s", name: "", cpuPercent: 1e9, rssBytes: 0, processCount: 0, elapsedSeconds: nil).name == "session")
        #expect(SessionLoad(sessionId: "s", name: "n", cpuPercent: 1e9, rssBytes: 0, processCount: 0, elapsedSeconds: nil).cpuPercent == HealthBounds.maxProcessCPU)
    }

    @Test func usageWindowsValidate() throws {
        #expect(UsageWindow(usedPercent: .nan, resetsAt: nil, windowMinutes: nil, observedAt: Self.at) == nil)
        let window = try #require(UsageWindow(usedPercent: 120, resetsAt: nil, windowMinutes: 0, observedAt: Self.at))
        #expect(window.usedPercent == 100)
        #expect(window.windowMinutes == nil)
        #expect(!window.isStale(now: Self.at.addingTimeInterval(UsageWindow.staleAfter)))
        #expect(window.isStale(now: Self.at.addingTimeInterval(UsageWindow.staleAfter + 1)))
        #expect(CodexLimits(primary: nil, secondary: nil, planType: "\u{7}").planType == nil)
    }

    @Test func decodingIsTolerant() throws {
        let json = #"""
            {"sampledAt": 0, "thermal": "molten", "memoryPressure": "extreme", "futureField": 1,
             "codex": {"primary": {"usedPercent": -5, "observedAt": 0}, "secondary": {"usedPercent": 5, "observedAt": 0}, "planType": 7},
             "sessions": [{"sessionId": "s", "name": "n", "cpuPercent": 1, "rssBytes": 2, "processCount": 3}]}
            """#
        let health = try JSONDecoder().decode(StudioHealth.self, from: Data(json.utf8))
        #expect(health.thermal == .unknown)
        #expect(health.memoryPressure == .unknown)
        #expect(health.codex?.primary == nil)
        #expect(health.codex?.secondary?.usedPercent == 5)
        #expect(health.codex?.planType == nil)
        #expect(health.sessions.first?.elapsedSeconds == nil)
        let bare = try JSONDecoder().decode(StudioHealth.self, from: Data(#"{"sampledAt": 0, "codex": 5}"#.utf8))
        #expect(bare.thermal == .unknown)
        #expect(bare.sessions.isEmpty)
        #expect(bare.codex == nil)
    }

    @Test func enumsMapFromTheSystem() {
        #expect((0...4).map(ThermalLevel.init(rawState:)) == [.nominal, .fair, .serious, .critical, .unknown])
        #expect(ThermalLevel(rawState: -1) == .unknown)
        #expect([1, 2, 4, 3, nil].map(MemoryPressure.init(level:)) == [.normal, .warning, .critical, .unknown, .unknown])
    }
}
