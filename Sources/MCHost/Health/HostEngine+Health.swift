import Foundation
import MCProtocol

extension HostEngine {
    /// The sessions the health sampler measures: each id and name with the processes its
    /// agent runs as (`rootPIDs(of:)`). Nil when the store cannot be read (the sample then
    /// has no per-session load and no process count).
    public func healthSessions() async -> [HealthSessionRef]? {
        guard let sessions = try? store.sessions() else { return nil }
        var refs: [HealthSessionRef] = []
        for session in sessions {
            refs.append(HealthSessionRef(id: session.id, name: session.name, roots: await rootPIDs(of: session.id)))
        }
        return refs
    }
}

extension HealthMonitor {
    /// The host's monitor: the real probes, measuring `engine`'s sessions by their processes.
    public static func forHost(engine: HostEngine, runner: ProcessRunning, home: String) -> HealthMonitor {
        let sampler = HealthSampler(
            runner: runner, tools: HealthSampler.Tools(), home: home, sessions: { await engine.healthSessions() })
        return HealthMonitor(sampler: sampler)
    }
}
