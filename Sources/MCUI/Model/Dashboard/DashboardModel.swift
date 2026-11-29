import Foundation
import MCProtocol

/// One gauge: a title, the value, a bar (when there is a share to draw) and a caption.
public struct MeterModel: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let value: String
    /// 0…1, or nil for a gauge without a bar.
    public let fraction: Double?
    public let level: UsageLevel
    /// A reset countdown, "not reported", or why the value is what it is.
    public let caption: String
    /// The reading is old: it may no longer be true.
    public let isStale: Bool

    init(id: String, title: String, value: String, fraction: Double?, level: UsageLevel, caption: String, isStale: Bool = false) {
        self.id = id
        self.title = title
        self.value = value
        self.fraction = fraction.map { min(max($0, 0), 1) }
        self.level = level
        self.caption = caption
        self.isStale = isStale
    }

    static func unavailable(id: String, title: String, caption: String = "not reported") -> MeterModel {
        MeterModel(id: id, title: title, value: "—", fraction: nil, level: .unavailable, caption: caption)
    }
}

/// One session in the Sessions card: what it uses, with each value's level.
public struct SessionLoadRow: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let cpu: String
    public let cpuLevel: UsageLevel
    public let memory: String
    public let memoryLevel: UsageLevel
    /// "running 2d 4h", flagged when long-running.
    public let uptime: String?
    public let isLongRunning: Bool
    public let context: String?
    public let contextLevel: UsageLevel
    /// "≈ $4.20".
    public let cost: String?

    /// The row's worst level, to put trouble first.
    var level: UsageLevel { max(cpuLevel, memoryLevel, contextLevel) }
}

/// What the dashboard shows, derived from `DashboardData` when it changes.
public struct DashboardModel: Equatable, Sendable {
    public static let maxSessionRows = 8
    public static let costNote = "≈ list price, not a bill"

    public let usage: [MeterModel]
    public let health: [MeterModel]
    /// "Up 13d 21h · 4 tmux sessions · sampled 5 s ago", or why there is no sample.
    public let healthFacts: String
    public let healthIsStale: Bool
    public let sessions: [SessionLoadRow]
    /// The sidebar's small meter: Claude weekly, else Codex's first window, else nothing.
    public let compact: MeterModel?

    public static func make(_ data: DashboardData, sessions: [SessionInfo], now: Date) -> DashboardModel {
        let claudeWeekly = window(data.claude.weekly, id: "claude-weekly", title: "Claude weekly", now: now)
        let codex = codexMeters(data.health?.codex, now: now)
        var usage = [claudeWeekly]
        if let fiveHour = data.claude.fiveHour {
            usage.append(window(fiveHour, id: "claude-5h", title: "Claude 5-hour", now: now))
        }
        usage.append(window(data.claude.fable, id: "fable-weekly", title: "Fable weekly", now: now))
        usage += codex
        usage.append(budget(data.budget, now: now))
        let stale = data.health.map { now.timeIntervalSince($0.sampledAt) > Thresholds.healthStaleAfter } ?? false
        let compact = [claudeWeekly, codex[0]].first { $0.level != .unavailable }
        return DashboardModel(
            usage: usage,
            health: healthMeters(data.health, stale: stale),
            healthFacts: facts(data.health, now: now),
            healthIsStale: stale,
            sessions: rows(sessions, data: data),
            compact: compact
        )
    }

    // MARK: Usage

    static func window(_ window: UsageWindow?, id: String, title: String, now: Date) -> MeterModel {
        guard let window else { return .unavailable(id: id, title: title) }
        let stale = window.isStale(now: now)
        let resets = DashboardFormat.resets(at: window.resetsAt, now: now)
        let seen = "seen " + DashboardFormat.duration(now.timeIntervalSince(window.observedAt)) + " ago"
        let caption = stale ? ["stale", seen].joined(separator: " · ") : resets ?? seen
        return MeterModel(
            id: id, title: title, value: DashboardFormat.percent(window.usedPercent), fraction: window.usedPercent / 100,
            level: .of(window.usedPercent, warning: Thresholds.usage.warning, critical: Thresholds.usage.critical),
            caption: caption, isStale: stale)
    }

    static func codexMeters(_ limits: CodexLimits?, now: Date) -> [MeterModel] {
        guard let limits, limits.primary != nil || limits.secondary != nil else {
            return [.unavailable(id: "codex-primary", title: "Codex", caption: "not available")]
        }
        return [("codex-primary", limits.primary), ("codex-secondary", limits.secondary)].compactMap { id, value in
            value.map { window($0, id: id, title: "Codex " + windowName($0.windowMinutes, fallback: id), now: now) }
        }
    }

    static func windowName(_ minutes: Int?, fallback id: String) -> String {
        switch minutes {
        case 10_080: "weekly"
        case 300: "5-hour"
        default: id == "codex-primary" ? "primary" : "secondary"
        }
    }

    static func budget(_ budget: SupervisorBudget?, now: Date) -> MeterModel {
        let title = "Supervisor"
        guard let budget else { return .unavailable(id: "supervisor", title: title) }
        guard budget.state != .notConfigured, budget.monthlyCapUSD.isFinite, budget.monthlyCapUSD > 0,
              budget.spentUSD.isFinite, budget.spentUSD >= 0
        else { return .unavailable(id: "supervisor", title: title, caption: "not configured") }
        let percent = budget.spentUSD / budget.monthlyCapUSD * 100
        let stateLevel: UsageLevel = switch budget.state {
        case .stopped: .critical
        case .limited: .warning
        case .active, .notConfigured: .normal
        }
        let reason = budget.reason.map { CardText.plain($0, maxLength: 48) }.flatMap { $0.isEmpty ? nil : $0 }
        let caption = [reason, DashboardFormat.resets(at: budget.periodEnd, now: now)].compactMap { $0 }.joined(separator: " · ")
        return MeterModel(
            id: "supervisor", title: title,
            value: DashboardFormat.dollars(budget.spentUSD) + " / " + DashboardFormat.dollars(budget.monthlyCapUSD),
            fraction: percent / 100,
            level: max(stateLevel, .of(percent, warning: Thresholds.usage.warning, critical: Thresholds.usage.critical)),
            caption: caption)
    }

    // MARK: Health

    static func healthMeters(_ health: StudioHealth?, stale: Bool) -> [MeterModel] {
        guard let health else {
            return [
                .unavailable(id: "cpu", title: "CPU", caption: "no sample"),
                .unavailable(id: "memory", title: "Memory", caption: "no sample"),
                .unavailable(id: "disk", title: "Disk", caption: "no sample"),
                .unavailable(id: "thermal", title: "Thermal", caption: "no sample"),
            ]
        }
        return [cpu(health, stale: stale), memory(health, stale: stale), disk(health, stale: stale), thermal(health, stale: stale)]
    }

    static func cpu(_ health: StudioHealth, stale: Bool) -> MeterModel {
        guard let cpu = health.cpuPercent else { return .unavailable(id: "cpu", title: "CPU") }
        return MeterModel(
            id: "cpu", title: "CPU", value: DashboardFormat.percent(cpu), fraction: cpu / 100,
            level: .of(cpu, warning: Thresholds.cpu.warning, critical: Thresholds.cpu.critical),
            caption: "all cores", isStale: stale)
    }

    static func memory(_ health: StudioHealth, stale: Bool) -> MeterModel {
        guard let used = health.memoryUsedBytes, let total = health.memoryTotalBytes, total > 0 else {
            return .unavailable(id: "memory", title: "Memory")
        }
        let pressure = health.memoryPressure == .unknown ? "pressure unknown" : "pressure " + health.memoryPressure.rawValue
        return MeterModel(
            id: "memory", title: "Memory",
            value: DashboardFormat.bytes(used) + " / " + DashboardFormat.bytes(total),
            fraction: Double(used) / Double(total),
            level: max(.normal, Thresholds.memory(health.memoryPressure)), caption: pressure, isStale: stale)
    }

    static func disk(_ health: StudioHealth, stale: Bool) -> MeterModel {
        guard let free = health.diskFreeBytes, let total = health.diskTotalBytes, total > 0 else {
            return .unavailable(id: "disk", title: "Disk")
        }
        let usedPercent = 100 - Double(free) / Double(total) * 100
        return MeterModel(
            id: "disk", title: "Disk", value: DashboardFormat.bytes(free) + " free", fraction: usedPercent / 100,
            level: .of(usedPercent, warning: Thresholds.disk.warning, critical: Thresholds.disk.critical),
            caption: DashboardFormat.percent(usedPercent) + " of " + DashboardFormat.bytes(total) + " used", isStale: stale)
    }

    static func thermal(_ health: StudioHealth, stale: Bool) -> MeterModel {
        guard health.thermal != .unknown else { return .unavailable(id: "thermal", title: "Thermal") }
        return MeterModel(
            id: "thermal", title: "Thermal", value: health.thermal.rawValue, fraction: nil,
            level: Thresholds.thermal(health.thermal), caption: "battery n/a", isStale: stale)
    }

    static func facts(_ health: StudioHealth?, now: Date) -> String {
        guard let health else { return "Waiting for the first sample from the Studio" }
        let uptime = health.uptimeSeconds.map { "Up " + DashboardFormat.duration($0) }
        // A host from before structured sessions counted its tmux sessions.
        let unit = health.countsTmuxSessions ? ("tmux session", "tmux sessions") : ("agent process", "agent processes")
        let agents = health.agentProcessCount.map { "\($0) " + ($0 == 1 ? unit.0 : unit.1) }
        let sampled = "sampled " + DashboardFormat.duration(now.timeIntervalSince(health.sampledAt)) + " ago"
        return [uptime, agents, sampled].compactMap { $0 }.joined(separator: " · ")
    }

    // MARK: Sessions

    static func rows(_ sessions: [SessionInfo], data: DashboardData) -> [SessionLoadRow] {
        let loads = Dictionary((data.health?.sessions ?? []).map { ($0.sessionId, $0) }, uniquingKeysWith: { first, _ in first })
        let rows = sessions.map { row($0, load: loads[$0.id], usage: data.sessionUsage[$0.id]) }
        return Array(rows.enumerated().sorted { a, b in
            if a.element.level != b.element.level { return a.element.level > b.element.level }
            let (cpuA, cpuB) = (loads[a.element.id]?.cpuPercent ?? -1, loads[b.element.id]?.cpuPercent ?? -1)
            return cpuA != cpuB ? cpuA > cpuB : a.offset < b.offset
        }.map(\.element).prefix(maxSessionRows))
    }

    static func row(_ session: SessionInfo, load: SessionLoad?, usage: SessionUsage?) -> SessionLoadRow {
        let elapsed = load?.elapsedSeconds
        let context = usage?.contextPercent
        return SessionLoadRow(
            id: session.id,
            name: CardText.plain(session.displayName, maxLength: AppModel.Limits.name),
            cpu: load.map { DashboardFormat.percent($0.cpuPercent) } ?? "—",
            cpuLevel: .of(load?.cpuPercent, warning: Thresholds.sessionCPU.warning, critical: Thresholds.sessionCPU.critical),
            memory: load.map { DashboardFormat.bytes($0.rssBytes) } ?? "—",
            memoryLevel: .of(
                load.map { Double($0.rssBytes) }, warning: Double(Thresholds.sessionRSS.warning),
                critical: Double(Thresholds.sessionRSS.critical)),
            uptime: elapsed.map { "running " + DashboardFormat.duration($0) },
            isLongRunning: (elapsed ?? 0) >= Thresholds.longRunning,
            context: context.map { DashboardFormat.percent($0) + " context" },
            contextLevel: .of(context, warning: Thresholds.context.warning, critical: Thresholds.context.critical),
            cost: usage?.costUSD.map { "≈ " + DashboardFormat.dollars($0) })
    }
}
