import Foundation
import MCProtocol

extension HostEngine {
    /// The sessions the health sampler measures: each id with its tmux session name.
    /// Empty when the store cannot be read (the sample then has no per-session load).
    public func healthSessions() -> [HealthSessionRef] {
        ((try? store.sessions()) ?? []).map { HealthSessionRef(id: $0.id, name: $0.name) }
    }
}

extension HealthMonitor {
    /// The host's monitor: the real probes, measuring `engine`'s sessions on its tmux server.
    public static func forHost(
        engine: HostEngine, runner: ProcessRunning, tmux: URL, tmuxServer: String, home: String
    ) -> HealthMonitor {
        let sampler = HealthSampler(
            runner: runner, tools: HealthSampler.Tools(tmux: tmux, tmuxServer: tmuxServer), home: home,
            sessions: { await engine.healthSessions() }, codexLimits: { await engine.codexLimits() })
        return HealthMonitor(sampler: sampler)
    }
}
