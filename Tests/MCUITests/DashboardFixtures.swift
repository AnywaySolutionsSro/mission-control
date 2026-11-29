import Foundation
import MCProtocol
@testable import MCUI

/// Dashboard data at each level: normal, warning, critical and nothing reported.
@MainActor
enum DashboardFixtures {
    enum Level {
        case normal, warning, critical
    }

    static let now = Fixtures.now
    static let gib: UInt64 = 1 << 30

    static func window(_ percent: Double, resetsIn: TimeInterval = 3 * 86_400 + 4 * 3_600, minutes: Int? = 10_080, age: TimeInterval = 60) -> UsageWindow? {
        UsageWindow(usedPercent: percent, resetsAt: now.addingTimeInterval(resetsIn), windowMinutes: minutes, observedAt: now.addingTimeInterval(-age))
    }

    static func load(_ id: String, cpu: Double, rssGiB: Double, hours: Double) -> SessionLoad {
        SessionLoad(
            sessionId: id, name: id, cpuPercent: cpu, rssBytes: UInt64(rssGiB * Double(gib)), processCount: 4,
            elapsedSeconds: hours * 3_600)
    }

    static func health(_ level: Level) -> StudioHealth {
        let (cpu, pressure, freeGiB, thermal): (Double, MemoryPressure, UInt64, ThermalLevel) = switch level {
        case .normal: (23, .normal, 600, .nominal)
        case .warning: (76, .warning, 110, .serious)
        case .critical: (96, .critical, 25, .critical)
        }
        let loads: [SessionLoad] = switch level {
        case .normal: [load("s-9b10", cpu: 35, rssGiB: 1.2, hours: 3), load("s-7f3a", cpu: 4, rssGiB: 0.6, hours: 6)]
        case .warning: [load("s-9b10", cpu: 180, rssGiB: 3.5, hours: 30), load("s-7f3a", cpu: 12, rssGiB: 9, hours: 6)]
        case .critical: [load("s-9b10", cpu: 520, rssGiB: 30, hours: 50), load("s-e5d2", cpu: 2, rssGiB: 0.2, hours: 1)]
        }
        let codex = CodexLimits(
            primary: window(level == .normal ? 20 : level == .warning ? 80 : 95),
            secondary: level == .critical ? window(91, resetsIn: 1_800, minutes: 300) : nil, planType: "pro")
        return StudioHealth(
            sampledAt: now.addingTimeInterval(level == .critical ? -120 : -4), cpuPercent: cpu, memoryUsedBytes: 82 * gib, memoryTotalBytes: 128 * gib,
            memoryPressure: pressure, diskFreeBytes: freeGiB * gib, diskTotalBytes: 1_000 * gib, thermal: thermal,
            uptimeSeconds: 13 * 86_400 + 21 * 3_600, agentProcessCount: 5, sessions: loads, codex: codex)
    }

    static func budget(_ level: Level) -> SupervisorBudget {
        let (state, spent): (SupervisorBudget.State, Double) = switch level {
        case .normal: (.active, 41.2)
        case .warning: (.limited, 165)
        case .critical: (.stopped, 200)
        }
        return SupervisorBudget(
            state: state, monthlyCapUSD: 200, spentUSD: spent, periodStart: now.addingTimeInterval(-18 * 86_400),
            periodEnd: now.addingTimeInterval(12 * 86_400), reason: level == .normal ? nil : "past $160")
    }

    static func claude(_ level: Level) -> ClaudeUsage {
        switch level {
        case .normal: ClaudeUsage(weekly: window(36), fable: window(12))
        case .warning: ClaudeUsage(weekly: window(74), fable: window(71), fiveHour: window(40, resetsIn: 7_200, minutes: 300))
        case .critical: ClaudeUsage(weekly: window(93), fable: window(97, age: 20 * 60))
        }
    }

    static func usage(_ level: Level) -> [String: SessionUsage] {
        let context: Double = switch level {
        case .normal: 42
        case .warning: 88
        case .critical: 97
        }
        return [
            "s-9b10": SessionUsage(contextPercent: context, costUSD: 4.2),
            "s-7f3a": SessionUsage(contextPercent: 12, costUSD: nil),
        ]
    }

    /// The typical model on the Dashboard with every source at `level`.
    static func model(_ level: Level, sent: SentMessages? = nil) -> AppModel {
        let model = Models.typical()
        if let sent {
            model.onSend = { sent.record($0) }
        }
        model.show(.dashboard)
        model.apply(.health(health(level)))
        model.apply(.supervisorBudget(budget(level)))
        model.applyClaudeUsage(claude(level))
        for (id, value) in usage(level) {
            model.applySessionUsage(value, for: id)
        }
        return model
    }

    static func empty() -> AppModel {
        let model = Models.empty()
        model.show(.dashboard)
        return model
    }
}
