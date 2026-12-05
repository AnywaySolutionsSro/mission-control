import Foundation
import MCProtocol

extension HostEngine {
    /// The sessions the health sampler measures: each id and name with the processes its
    /// agent runs as (`rootPIDs(of:)`, all sessions at once: one tmux call at most, and a
    /// transport that is slow to answer does not hold the sample). Nil when the store cannot
    /// be read (the sample then has no per-session load and no process count).
    public func healthSessions() async -> [HealthSessionRef]? {
        guard let sessions = try? store.sessions() else { return nil }
        let roots = await rootPIDs(of: sessions)
        return sessions.map { HealthSessionRef(id: $0.id, name: $0.name, roots: roots[$0.id] ?? []) }
    }
}

extension HealthMonitor {
    /// The host's monitor: the real probes, measuring `engine`'s sessions by their processes.
    public static func forHost(engine: HostEngine, runner: ProcessRunning, home: String) -> HealthMonitor {
        let sampler = HealthSampler(
            runner: runner, tools: HealthSampler.Tools(), home: home, sessions: { await engine.healthSessions() },
            codexLimits: { await engine.codexLimits() })
        return HealthMonitor(sampler: sampler)
    }
}
