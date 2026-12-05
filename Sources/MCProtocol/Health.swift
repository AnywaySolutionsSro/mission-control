import Foundation

/// The Studio's thermal state (`ProcessInfo.ThermalState`); `unknown` for a value this
/// side does not know, so a newer peer's state never fails decoding.
public enum ThermalLevel: String, Codable, Sendable, Hashable, CaseIterable {
    case nominal, fair, serious, critical, unknown

    /// `ProcessInfo.ThermalState.rawValue` (0 nominal … 3 critical).
    public init(rawState: Int) {
        let known: [ThermalLevel] = [.nominal, .fair, .serious, .critical]
        self = known.indices.contains(rawState) ? known[rawState] : .unknown
    }

    public init(from decoder: any Decoder) throws {
        self = ThermalLevel(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
    }
}

/// The kernel's memory pressure (`kern.memorystatus_vm_pressure_level`: 1, 2, 4).
public enum MemoryPressure: String, Codable, Sendable, Hashable, CaseIterable {
    case normal, warning, critical, unknown

    public init(level: Int?) {
        switch level {
        case 1: self = .normal
        case 2: self = .warning
        case 4: self = .critical
        default: self = .unknown
        }
    }

    public init(from decoder: any Decoder) throws {
        self = MemoryPressure(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
    }
}

/// Bounds every number crossing the wire, so a broken or hostile peer cannot make the
/// dashboard draw nonsense.
public enum HealthBounds {
    public static let maxSessions = 64
    public static let maxNameLength = 64
    public static let maxPlanLength = 32
    /// 100 % per core on the largest Mac Studio, with room to spare.
    public static let maxProcessCPU = 100.0 * 256
    public static let maxBytes = UInt64(1) << 50
    public static let maxSeconds = 100.0 * 365 * 86_400
    public static let maxCount = 100_000

    /// 0…100, or nil for a non-finite or negative number.
    public static func percent(_ value: Double?) -> Double? {
        guard let value, value.isFinite, value >= 0 else { return nil }
        return min(value, 100)
    }

    static func clamp(_ value: Double, max upper: Double) -> Double {
        value.isFinite ? min(Swift.max(value, 0), upper) : 0
    }

    static func seconds(_ value: Double?) -> Double? {
        guard let value, value.isFinite, value >= 0 else { return nil }
        return min(value, maxSeconds)
    }

    static func bytes(_ value: UInt64?) -> UInt64? {
        value.map { min($0, maxBytes) }
    }

    static func count(_ value: Int?) -> Int? {
        value.map { min(Swift.max($0, 0), maxCount) }
    }

    static func text(_ value: String?, maxLength: Int) -> String? {
        guard let value else { return nil }
        let plain = TextSanitizer.plain(value, maxLength: maxLength)
        return plain.isEmpty ? nil : plain
    }
}

/// One usage window (a weekly limit, a five-hour limit): the share used and when it resets.
public struct UsageWindow: Codable, Sendable, Hashable {
    /// 0…100.
    public let usedPercent: Double
    public let resetsAt: Date?
    /// The window's length (10 080 for a week), if known.
    public let windowMinutes: Int?
    /// When this reading was taken; older than `UsageWindow.staleAfter` it is shown as stale.
    public let observedAt: Date
    /// The model the window counts alone ("Fable" for Claude's Fable-only weekly limit); nil
    /// for a window every model counts toward. Cleaned and at most `maxModelLength` long.
    public let model: String?
    /// The host saw this window's share drop sharply before its scheduled reset
    /// (`HostEngine.earlyReset`), at this time: a reset the provider gave early. Nil otherwise.
    public let resetEarlyAt: Date?

    /// A reading this old may no longer be true.
    public static let staleAfter: TimeInterval = 15 * 60
    public static let maxModelLength = 24
    /// How long a window is shown as reset early after the host saw it (`resetEarlyAt`).
    public static let earlyResetShownFor: TimeInterval = 12 * 3_600

    /// Nil when `usedPercent` is not a finite non-negative number.
    public init?(
        usedPercent: Double, resetsAt: Date?, windowMinutes: Int?, observedAt: Date, model: String? = nil,
        resetEarlyAt: Date? = nil
    ) {
        guard let percent = HealthBounds.percent(usedPercent) else { return nil }
        self.usedPercent = percent
        self.resetsAt = resetsAt
        self.windowMinutes = windowMinutes.flatMap { (1...HealthBounds.maxCount).contains($0) ? $0 : nil }
        self.observedAt = observedAt
        self.model = HealthBounds.text(model, maxLength: Self.maxModelLength)
        self.resetEarlyAt = resetEarlyAt
    }

    private enum CodingKeys: String, CodingKey {
        case usedPercent, resetsAt, windowMinutes, observedAt, model, resetEarlyAt
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let window = UsageWindow(
            usedPercent: try container.decode(Double.self, forKey: .usedPercent),
            resetsAt: try container.decodeIfPresent(Date.self, forKey: .resetsAt),
            windowMinutes: try container.decodeIfPresent(Int.self, forKey: .windowMinutes),
            observedAt: try container.decode(Date.self, forKey: .observedAt),
            model: try? container.decodeIfPresent(String.self, forKey: .model),
            resetEarlyAt: try? container.decodeIfPresent(Date.self, forKey: .resetEarlyAt)
        ) else {
            throw DecodingError.dataCorruptedError(forKey: .usedPercent, in: container, debugDescription: "invalid percent")
        }
        self = window
    }

    public func isStale(now: Date) -> Bool {
        now.timeIntervalSince(observedAt) > Self.staleAfter
    }
}

/// Codex's plan limits as its newest rollout last reported them.
public struct CodexLimits: Codable, Sendable, Hashable {
    public let primary: UsageWindow?
    public let secondary: UsageWindow?
    public let planType: String?

    public init(primary: UsageWindow?, secondary: UsageWindow?, planType: String?) {
        self.primary = primary
        self.secondary = secondary
        self.planType = HealthBounds.text(planType, maxLength: HealthBounds.maxPlanLength)
    }

    private enum CodingKeys: String, CodingKey {
        case primary, secondary, planType
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            primary: try? container.decodeIfPresent(UsageWindow.self, forKey: .primary),
            secondary: try? container.decodeIfPresent(UsageWindow.self, forKey: .secondary),
            planType: try? container.decodeIfPresent(String.self, forKey: .planType)
        )
    }
}

/// What one session's processes use: its root processes (its agent's, or its terminal's)
/// and everything under them.
public struct SessionLoad: Codable, Sendable, Hashable, Identifiable {
    public let sessionId: String
    public let name: String
    /// Summed `ps` %CPU, so a session busy on four cores reads 400.
    public let cpuPercent: Double
    public let rssBytes: UInt64
    public let processCount: Int
    /// How long its longest-running root process has run.
    public let elapsedSeconds: Double?

    public var id: String { sessionId }

    public init(sessionId: String, name: String, cpuPercent: Double, rssBytes: UInt64, processCount: Int, elapsedSeconds: Double?) {
        self.sessionId = String(sessionId.prefix(HealthBounds.maxNameLength))
        self.name = HealthBounds.text(name, maxLength: HealthBounds.maxNameLength) ?? "session"
        self.cpuPercent = HealthBounds.clamp(cpuPercent, max: HealthBounds.maxProcessCPU)
        self.rssBytes = min(rssBytes, HealthBounds.maxBytes)
        self.processCount = min(max(processCount, 0), HealthBounds.maxCount)
        self.elapsedSeconds = HealthBounds.seconds(elapsedSeconds)
    }

    private enum CodingKeys: String, CodingKey {
        case sessionId, name, cpuPercent, rssBytes, processCount, elapsedSeconds
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            sessionId: try container.decode(String.self, forKey: .sessionId),
            name: try container.decode(String.self, forKey: .name),
            cpuPercent: try container.decode(Double.self, forKey: .cpuPercent),
            rssBytes: try container.decode(UInt64.self, forKey: .rssBytes),
            processCount: try container.decode(Int.self, forKey: .processCount),
            elapsedSeconds: try container.decodeIfPresent(Double.self, forKey: .elapsedSeconds)
        )
    }
}

/// One sample of the Studio's health, sent every 10 s to clients that watch it.
/// Every field is optional or has a neutral value: a probe that fails leaves its part out.
public struct StudioHealth: Codable, Sendable, Hashable {
    public let sampledAt: Date
    /// All cores together, 0…100.
    public let cpuPercent: Double?
    public let memoryUsedBytes: UInt64?
    public let memoryTotalBytes: UInt64?
    public let memoryPressure: MemoryPressure
    /// The home folder's volume.
    public let diskFreeBytes: UInt64?
    public let diskTotalBytes: UInt64?
    public let thermal: ThermalLevel
    public let uptimeSeconds: Double?
    /// The agent processes the host runs for its sessions: each driven session's process and
    /// each terminal session's pane processes. Nil when they could not be counted.
    public let agentProcessCount: Int?
    /// The count came from a host from before structured sessions (`tmuxSessionCount`): it
    /// counts tmux sessions, not agent processes. Never sent.
    public let countsTmuxSessions: Bool
    /// The busiest first, at most `HealthBounds.maxSessions`.
    public let sessions: [SessionLoad]
    public let codex: CodexLimits?

    public init(
        sampledAt: Date, cpuPercent: Double? = nil, memoryUsedBytes: UInt64? = nil, memoryTotalBytes: UInt64? = nil,
        memoryPressure: MemoryPressure = .unknown, diskFreeBytes: UInt64? = nil, diskTotalBytes: UInt64? = nil,
        thermal: ThermalLevel = .unknown, uptimeSeconds: Double? = nil, agentProcessCount: Int? = nil,
        sessions: [SessionLoad] = [], codex: CodexLimits? = nil, countsTmuxSessions: Bool = false
    ) {
        self.sampledAt = sampledAt
        self.cpuPercent = HealthBounds.percent(cpuPercent)
        self.memoryTotalBytes = HealthBounds.bytes(memoryTotalBytes)
        self.memoryUsedBytes = HealthBounds.bytes(memoryUsedBytes).map { min($0, memoryTotalBytes ?? $0) }
        self.memoryPressure = memoryPressure
        self.diskTotalBytes = HealthBounds.bytes(diskTotalBytes)
        self.diskFreeBytes = HealthBounds.bytes(diskFreeBytes).map { min($0, diskTotalBytes ?? $0) }
        self.thermal = thermal
        self.uptimeSeconds = HealthBounds.seconds(uptimeSeconds)
        self.agentProcessCount = HealthBounds.count(agentProcessCount)
        self.countsTmuxSessions = countsTmuxSessions && agentProcessCount != nil
        self.sessions = Array(sessions.sorted(by: Self.busier).prefix(HealthBounds.maxSessions))
        self.codex = codex
    }

    static func busier(_ a: SessionLoad, _ b: SessionLoad) -> Bool {
        a.cpuPercent != b.cpuPercent ? a.cpuPercent > b.cpuPercent : a.sessionId < b.sessionId
    }

    private enum CodingKeys: String, CodingKey {
        case sampledAt, cpuPercent, memoryUsedBytes, memoryTotalBytes, memoryPressure, diskFreeBytes, diskTotalBytes
        case thermal, uptimeSeconds, agentProcessCount, sessions, codex
    }

    /// What a host from before structured sessions sent instead of `agentProcessCount`.
    private enum LegacyKeys: String, CodingKey {
        case tmuxSessionCount
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let count = try container.decodeIfPresent(Int.self, forKey: .agentProcessCount)
        let legacy = try decoder.container(keyedBy: LegacyKeys.self).decodeIfPresent(Int.self, forKey: .tmuxSessionCount)
        self.init(
            sampledAt: try container.decode(Date.self, forKey: .sampledAt),
            cpuPercent: try container.decodeIfPresent(Double.self, forKey: .cpuPercent),
            memoryUsedBytes: try container.decodeIfPresent(UInt64.self, forKey: .memoryUsedBytes),
            memoryTotalBytes: try container.decodeIfPresent(UInt64.self, forKey: .memoryTotalBytes),
            memoryPressure: try container.decodeIfPresent(MemoryPressure.self, forKey: .memoryPressure) ?? .unknown,
            diskFreeBytes: try container.decodeIfPresent(UInt64.self, forKey: .diskFreeBytes),
            diskTotalBytes: try container.decodeIfPresent(UInt64.self, forKey: .diskTotalBytes),
            thermal: try container.decodeIfPresent(ThermalLevel.self, forKey: .thermal) ?? .unknown,
            uptimeSeconds: try container.decodeIfPresent(Double.self, forKey: .uptimeSeconds),
            agentProcessCount: count ?? legacy,
            sessions: try container.decodeIfPresent([SessionLoad].self, forKey: .sessions) ?? [],
            codex: try? container.decodeIfPresent(CodexLimits.self, forKey: .codex),
            countsTmuxSessions: count == nil
        )
    }
}
