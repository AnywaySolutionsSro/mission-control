import Foundation
import Testing
@testable import MCProtocol

/// USG1: each agent's subscription windows, as the host sends them to a client that reads them.
struct AgentUsageProtocolTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    static func window(_ percent: Double, minutes: Int?, model: String? = nil) -> UsageWindow? {
        UsageWindow(usedPercent: percent, resetsAt: now.addingTimeInterval(3_600), windowMinutes: minutes, observedAt: now, model: model)
    }

    @Test func theMessageTravels() throws {
        let usage = AgentUsage(
            agent: .codex, windows: [Self.window(12, minutes: 300), Self.window(40, minutes: 10_080)].compactMap { $0 },
            limitReached: false, observedAt: Self.now)
        let message = ServerMessage.agentUsage([usage])
        #expect(try LineCodec.decode(ServerMessage.self, from: LineCodec.encode(message)) == message)
        #expect(usage.window(minutes: 10_080)?.usedPercent == 40)
        #expect(usage.window(minutes: 60) == nil)
    }

    @Test func windowsAreShortestFirstOnePerLengthAndBounded() {
        let windows = [
            Self.window(1, minutes: 10_080), Self.window(2, minutes: nil), Self.window(3, minutes: 300),
            Self.window(4, minutes: 300), Self.window(5, minutes: 60), Self.window(6, minutes: 1_440), Self.window(7, minutes: 43_200),
            Self.window(8, minutes: 10_080, model: "Fable"), Self.window(9, minutes: 10_080, model: "Opus"),
            Self.window(10, minutes: 10_080, model: "Fable"), Self.window(11, minutes: 20), Self.window(12, minutes: 30),
        ].compactMap { $0 }
        let usage = AgentUsage(agent: .claude, windows: windows, limitReached: true, observedAt: Self.now)
        // Every-model weekly before the per-model ones; the second Fable window is the same window.
        #expect(usage.windows.map(\.usedPercent) == [11, 12, 5, 3, 6, 1, 8, 9])
        #expect(usage.window(minutes: 10_080, model: "Opus")?.usedPercent == 9)
        #expect(usage.windows.count == AgentUsage.maxWindows)
        #expect(usage.limitReached)
    }

    @Test func aWindowWithoutALengthIsKeptLastAndOnlyOnce() {
        let usage = AgentUsage(
            agent: .codex, windows: [Self.window(2, minutes: nil), Self.window(9, minutes: nil), Self.window(3, minutes: 300)].compactMap { $0 },
            limitReached: false, observedAt: Self.now)
        #expect(usage.windows.map(\.usedPercent) == [3, 2])
    }

    /// A malformed window is left out; the rest of the report stands.
    @Test func anUnreadableWindowIsDroppedNotTheReport() throws {
        let line = #"""
        {"agent":"codex","windows":[{"usedPercent":-4,"observedAt":0},{"usedPercent":"x"},{"usedPercent":30,"windowMinutes":10080,"observedAt":0}],"limitReached":false,"observedAt":0}
        """#
        let usage = try JSONDecoder().decode(AgentUsage.self, from: Data(line.utf8))
        #expect(usage.windows.map(\.usedPercent) == [30])
        #expect(usage.agent == .codex)
    }

    @Test func aReportWithoutWindowsOrFlagsHasNone() throws {
        let usage = try JSONDecoder().decode(AgentUsage.self, from: Data(#"{"agent":"codex","observedAt":0}"#.utf8))
        #expect(usage.windows.isEmpty && !usage.limitReached && !usage.usingExtraUsage)
    }

    @Test func aNewerHostsAgentDecodesAsUnknownAndIsDropped() throws {
        let line = #"{"agent":"gemini","windows":[],"limitReached":false,"observedAt":0}"#
        let usage = try JSONDecoder().decode(AgentUsage.self, from: Data(line.utf8))
        #expect(usage.agent == .unknown)
        let codex = AgentUsage(agent: .codex, windows: [], limitReached: true, observedAt: Self.now)
        let second = AgentUsage(agent: .codex, windows: [], limitReached: false, observedAt: Self.now)
        #expect(AgentUsage.bounded([usage, codex, second]) == [codex])
        #expect(AgentUsage.bounded(Array(repeating: codex, count: 10_000)) == [codex])
    }

    @Test func aWindowsModelIsCleanedBoundedAndOptional() throws {
        let hostile = try #require(Self.window(1, minutes: 10_080, model: "\u{1B}[31mFa\u{202E}ble" + String(repeating: "x", count: 100)))
        #expect(hostile.model?.hasPrefix("Fable") == true && hostile.model!.count <= UsageWindow.maxModelLength + 1)
        #expect(Self.window(1, minutes: 300, model: "\u{7}")?.model == nil)
        // An older peer's window has no model; a newer one's unreadable model is no model.
        let old = #"{"usedPercent":5,"observedAt":0}"#
        #expect(try JSONDecoder().decode(UsageWindow.self, from: Data(old.utf8)).model == nil)
        let odd = #"{"usedPercent":5,"observedAt":0,"model":7}"#
        #expect(try JSONDecoder().decode(UsageWindow.self, from: Data(odd.utf8)).model == nil)
        let scoped = try #require(Self.window(3, minutes: 10_080, model: "Fable"))
        #expect(try JSONDecoder().decode(UsageWindow.self, from: JSONEncoder().encode(scoped)) == scoped)
    }

    @Test func bothSidesAnnounceIt() {
        #expect(HostFeature.current.contains(.agentUsage))
        #expect(ClientFeature.current.contains(.agentUsage))
    }
}
