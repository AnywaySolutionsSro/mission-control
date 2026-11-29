import Foundation
import MCProtocol

/// A session as the health sampler sees it: its id and its tmux session name.
public struct HealthSessionRef: Sendable, Hashable {
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

/// Takes one `StudioHealth` sample. Every probe is an argument-array process or a system
/// call with a bounded result; a probe that fails leaves its part of the sample out.
public struct HealthSampler: Sendable {
    public struct Tools: Sendable {
        public var vmStat = URL(fileURLWithPath: "/usr/bin/vm_stat")
        public var sysctl = URL(fileURLWithPath: "/usr/sbin/sysctl")
        public var ps = URL(fileURLWithPath: "/bin/ps")
        public var tmux: URL
        public var tmuxServer: String

        public init(tmux: URL, tmuxServer: String) {
            self.tmux = tmux
            self.tmuxServer = tmuxServer
        }
    }

    static let sysctlNames = ["hw.memsize", "hw.ncpu", "kern.boottime", "kern.memorystatus_vm_pressure_level"]

    let runner: ProcessRunning
    let tools: Tools
    let clock: @Sendable () -> Date
    /// `ProcessInfo.ThermalState.rawValue`.
    let thermalState: @Sendable () -> Int
    let diskSpace: @Sendable () -> (free: UInt64, total: UInt64)?
    /// Codex's subscription windows as a Codex session last reported them (`HostEngine.codexLimits`).
    let codexLimits: @Sendable () async -> CodexLimits?
    let sessions: @Sendable () async -> [HealthSessionRef]

    public init(
        runner: ProcessRunning,
        tools: Tools,
        home: String,
        sessions: @escaping @Sendable () async -> [HealthSessionRef],
        clock: @escaping @Sendable () -> Date = { Date() },
        thermalState: @escaping @Sendable () -> Int = { ProcessInfo.processInfo.thermalState.rawValue },
        diskSpace: (@Sendable () -> (free: UInt64, total: UInt64)?)? = nil,
        codexLimits: @escaping @Sendable () async -> CodexLimits? = { nil }
    ) {
        self.runner = runner
        self.tools = tools
        self.clock = clock
        self.thermalState = thermalState
        self.diskSpace = diskSpace ?? { Self.diskSpace(home: home) }
        self.codexLimits = codexLimits
        self.sessions = sessions
    }

    public func sample() async -> StudioHealth {
        let now = clock()
        let info = HealthParsers.systemInfo(sysctl: await output(tools.sysctl, Self.sysctlNames) ?? "")
        let memoryUsed = (await output(tools.vmStat, [])).flatMap(HealthParsers.memoryUsed(vmStat:))
        let rows = HealthParsers.processes(ps: await output(tools.ps, ["-axo", "pid=,ppid=,pcpu=,rss=,etime="]) ?? "")
        let paneText = await output(tools.tmux, ["-L", tools.tmuxServer, "list-panes", "-a", "-F", "#{session_name} #{pane_pid}"])
        let panes = HealthParsers.panes(tmux: paneText ?? "")
        let tree = ProcessLoadTree(rows)
        let loads = await sessions().compactMap { session in
            panes[session.name].flatMap { tree.load(roots: $0, sessionId: session.id, name: session.name) }
        }
        let disk = diskSpace()
        return StudioHealth(
            sampledAt: now,
            cpuPercent: rows.isEmpty ? nil : info.cpuCount.map { tree.overallCPU(cores: $0) },
            memoryUsedBytes: memoryUsed,
            memoryTotalBytes: info.memoryBytes,
            memoryPressure: MemoryPressure(level: info.pressureLevel),
            diskFreeBytes: disk?.free,
            diskTotalBytes: disk?.total,
            thermal: ThermalLevel(rawState: thermalState()),
            uptimeSeconds: info.bootTime.map { now.timeIntervalSince1970 - $0 },
            tmuxSessionCount: paneText.map { _ in panes.count },
            sessions: loads,
            codex: await codexLimits()
        )
    }

    /// The process's stdout when it exits 0, else nil.
    func output(_ executable: URL, _ args: [String]) async -> String? {
        guard let result = try? await runner.run(executable, args, stdin: nil), result.status == 0 else { return nil }
        return String(decoding: result.stdout, as: UTF8.self)
    }

    /// Free and total bytes of the volume holding `home` ("available for important usage",
    /// what Finder shows as free).
    static func diskSpace(home: String) -> (free: UInt64, total: UInt64)? {
        let keys: Set<URLResourceKey> = [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey]
        guard let values = try? URL(fileURLWithPath: home, isDirectory: true).resourceValues(forKeys: keys),
              let free = values.volumeAvailableCapacityForImportantUsage, free >= 0,
              let total = values.volumeTotalCapacity, total > 0
        else { return nil }
        return (UInt64(free), UInt64(total))
    }
}
