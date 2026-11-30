import Foundation
import MCProtocol

/// The Usage card's agent rows and the sidebar's meters, built once from the same windows so
/// the two always agree. One row per window an agent reports, every one with its reset and
/// how old the reading is. An agent that is shown but has reported nothing yet has one row,
/// "not known yet", and never a bar.
enum UsageMeters {
    /// The agents in the order they are shown.
    static let agents: [AgentKind] = [.claude, .codex]
    static let notKnown = "not known yet"
    static let extraUsage = "using extra usage"

    /// One agent's windows and whether it runs on extra usage.
    struct Source: Equatable {
        let windows: [UsageWindow]
        let usingExtraUsage: Bool
    }

    /// The agent rows (Claude's, then Codex's) and the sidebar's one meter per agent.
    /// `installed`: the agents the inventory found; nil before it is known, when the Usage card
    /// shows Claude and Codex only once it has reported, and the sidebar only agents that have.
    static func make(_ data: DashboardData, installed: Set<AgentKind>?, now: Date) -> (rows: [MeterModel], sidebar: [MeterModel]) {
        var rows: [MeterModel] = []
        var sidebar: [MeterModel] = []
        for agent in shownAgents(data, installed: installed) {
            let source = source(agent, data)
            let agentRows = self.rows(agent, source, now: now)
            rows += agentRows
            // Before the inventory is known, the sidebar shows only what has been read.
            if installed != nil || !source.windows.isEmpty {
                sidebar.append(agentRows[source.windows.isEmpty ? 0 : primaryIndex(source.windows)])
            }
        }
        return (rows, sidebar)
    }

    /// The agents the card shows: the installed ones, or before the inventory is known, Claude
    /// and any agent with a reading.
    static func shownAgents(_ data: DashboardData, installed: Set<AgentKind>?) -> [AgentKind] {
        agents.filter { installed?.contains($0) ?? ($0 == .claude || !source($0, data).windows.isEmpty) }
    }

    /// What the host sent (`ServerMessage.agentUsage`), else what an older host sends: Claude's
    /// windows from `HostEvent.usage`, Codex's from the health sample.
    static func source(_ agent: AgentKind, _ data: DashboardData) -> Source {
        if let report = data.agentUsage[agent] {
            return Source(windows: report.windows, usingExtraUsage: report.usingExtraUsage)
        }
        let windows: [UsageWindow?] = switch agent {
        case .claude: [data.claude.fiveHour, data.claude.weekly, data.claude.fable.flatMap { scoped($0, model: "Fable") }]
        default: [data.health?.codex?.primary, data.health?.codex?.secondary]
        }
        return Source(windows: windows.compactMap { $0 }, usingExtraUsage: false)
    }

    static func scoped(_ window: UsageWindow, model: String) -> UsageWindow? {
        UsageWindow(
            usedPercent: window.usedPercent, resetsAt: window.resetsAt, windowMinutes: window.windowMinutes,
            observedAt: window.observedAt, model: model, resetEarlyAt: window.resetEarlyAt)
    }

    // MARK: Rows

    static func rows(_ agent: AgentKind, _ source: Source, now: Date) -> [MeterModel] {
        guard !source.windows.isEmpty else { return [unknown(agent)] }
        let primary = primaryIndex(source.windows)
        var ids = Set<String>()
        return source.windows.enumerated().map { index, window in
            var id = rowId(agent, window)
            if !ids.insert(id).inserted { id += "-\(index)" }
            return row(
                window, id: id, title: title(agent, window), extra: source.usingExtraUsage && index == primary, now: now)
        }
    }

    static func unknown(_ agent: AgentKind) -> MeterModel {
        .unavailable(id: agent.rawValue + "-weekly", title: name(agent) + " weekly", caption: notKnown)
    }

    /// The agent's headline row: its every-model weekly window, else its first every-model
    /// window, else its first.
    static func primaryIndex(_ windows: [UsageWindow]) -> Int {
        windows.firstIndex { $0.windowMinutes == 10_080 && $0.model == nil } ?? windows.firstIndex { $0.model == nil } ?? 0
    }

    /// "resets in 4d 20h · as of 3m ago", led by an early reset and extra usage when there are.
    /// A window whose reset time has passed was emptied since it was read: "not known yet ·
    /// reset 3m ago", with no value and no bar, until a new reading arrives.
    static func row(_ window: UsageWindow, id: String, title: String, extra: Bool, now: Date) -> MeterModel {
        if let reset = window.resetsAt, reset <= now {
            let ago = "reset " + DashboardFormat.duration(now.timeIntervalSince(reset)) + " ago"
            return .unavailable(id: id, title: title, caption: notKnown + " · " + ago)
        }
        let percent = DashboardFormat.percent(window.usedPercent)
        let early = window.resetEarlyAt.flatMap {
            now.timeIntervalSince($0) < UsageWindow.earlyResetShownFor ? "Reset early, now " + percent : nil
        }
        let caption = [
            early, extra ? extraUsage : nil, DashboardFormat.resets(at: window.resetsAt, now: now),
            "as of " + DashboardFormat.duration(now.timeIntervalSince(window.observedAt)) + " ago",
        ].compactMap { $0 }.joined(separator: " · ")
        return MeterModel(
            id: id, title: title, value: percent, fraction: window.usedPercent / 100,
            level: .of(window.usedPercent, warning: Thresholds.usage.warning, critical: Thresholds.usage.critical),
            caption: caption, isStale: window.isStale(now: now))
    }

    // MARK: Names

    static func name(_ agent: AgentKind) -> String {
        agent == .claude ? "Claude" : "Codex"
    }

    /// "Claude weekly", "Codex 5-hour"; a per-model window by its model: "Fable weekly".
    static func title(_ agent: AgentKind, _ window: UsageWindow) -> String {
        (window.model ?? name(agent)) + " " + lengthName(window.windowMinutes)
    }

    static func lengthName(_ minutes: Int?) -> String {
        switch minutes {
        case 10_080?: "weekly"
        case let minutes? where minutes % 60 == 0: "\(minutes / 60)-hour"
        case let minutes?: "\(minutes)-minute"
        case nil: "limit"
        }
    }

    static func rowId(_ agent: AgentKind, _ window: UsageWindow) -> String {
        let length = switch window.windowMinutes {
        case 10_080?: "weekly"
        case 300?: "5h"
        case let minutes?: "\(minutes)m"
        case nil: "limit"
        }
        return [agent.rawValue, length, window.model?.lowercased()].compactMap { $0 }.joined(separator: "-")
    }
}
