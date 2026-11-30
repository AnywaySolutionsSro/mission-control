import Darwin
import Foundation
import MCProtocol

/// What the supervisor's Studio reads may start: `ps`, `sysctl` and `vm_stat` for a health
/// sample, `ps` and `lsof` for a port scan, each through `runner` (argument arrays, bounded
/// output, each run with the runner's own timeout). Without a runner neither read is
/// available. `ownPID` is the app itself: a port scan never looks under it. `deadline` is how
/// long one call may keep the supervisor waiting. There is no live default: `HostRuntime`
/// passes the port runner the composition root built.
public struct SupervisorStudioSources: Sendable {
    public let runner: (any ProcessRunning)?
    public let ownPID: Int32
    public let deadline: Duration

    /// One call waits at most this long by default.
    public static let standardDeadline: Duration = .seconds(15)

    public init(runner: (any ProcessRunning)?, ownPID: Int32 = getpid(), deadline: Duration = standardDeadline) {
        self.runner = runner
        self.ownPID = ownPID
        self.deadline = deadline
    }

    /// No runner: health and ports are not available.
    public static let none = SupervisorStudioSources(runner: nil)
}

/// One port scan for the supervisor: the ports of the sessions scanned, and how many sessions
/// were left out because their processes did not fit in the scan.
public struct SupervisorPortScan: Sendable, Equatable {
    public let ports: [SessionPort]
    public let skipped: Int

    public init(ports: [SessionPort], skipped: Int) {
        self.ports = ports
        self.skipped = skipped
    }
}

/// What the supervisor's `studio_health` and `session_ports` ask the engine. Reads only: one
/// health sample, or one port scan, per call, of the sessions the run may read, within the
/// sources' deadline. Neither sends a session anything or starts an agent; the sessions'
/// processes come from what the engine already holds.
extension HostEngine {
    /// At most this many processes are handed to one `lsof` for the supervisor's scan.
    static let maxScannedPIDs = 4_096

    /// One fresh health sample (`HealthSampler`): CPU, memory, the home folder's volume
    /// (`supervisorVolume`), the thermal state and the load of the sessions `sessionIds`
    /// names (filtered before `StudioHealth` keeps the busiest 64). Nil without a runner, or
    /// when the sample is not taken within the deadline.
    public func supervisorHealth(sessionIds: [String], using sources: SupervisorStudioSources) async -> StudioHealth? {
        guard let runner = sources.runner else { return nil }
        let volume = supervisorVolume().map { (free: UInt64(max($0.free, 0)), total: UInt64(max($0.total, 0))) }
        let wanted = Set(sessionIds)
        let sampler = HealthSampler(
            runner: runner, tools: HealthSampler.Tools(), home: Self.noHome,
            sessions: { await self.healthSessions()?.filter { wanted.contains($0.id) } },
            clock: clock, diskSpace: { volume })
        guard case .finished(let health) = await BoundedWork.run(within: sources.deadline, { await sampler.sample() }) else {
            return nil
        }
        return health
    }

    /// The ports the processes of the sessions `sessionIds` names listen on, from one scan
    /// (`PortScanner.scan`) within the deadline. Unknown ids are left out; sessions without
    /// processes have none, and with no process at all nothing is started. Nil without a
    /// runner, when the store or tmux cannot be read, when a transport does not say which
    /// process it runs in time, when `ps` or `lsof` fails, or past the deadline.
    public func supervisorPorts(sessionIds: [String], using sources: SupervisorStudioSources) async -> SupervisorPortScan? {
        guard let runner = sources.runner else { return nil }
        let outcome = await BoundedWork.run(within: sources.deadline) {
            await self.scanPorts(sessionIds, runner: runner, ownPID: sources.ownPID)
        }
        guard case .finished(let scan) = outcome else { return nil }
        return scan
    }

    private func scanPorts(_ ids: [String], runner: any ProcessRunning, ownPID: Int32) async -> SupervisorPortScan? {
        guard let stored = try? store.sessions() else { return nil }
        // Stored ids are unique (the store's key).
        let byId = Dictionary(grouping: stored, by: \.id).compactMapValues(\.first)
        var seen = Set<String>()
        let sessions = ids.filter { seen.insert($0).inserted }.compactMap { byId[$0] }
        guard let roots = await strictRoots(of: sessions) else { return nil }
        let owners = sessions.compactMap { session in roots[session.id].flatMap { $0.isEmpty ? nil : (id: session.id, roots: $0) } }
        guard !owners.isEmpty else { return SupervisorPortScan(ports: [], skipped: 0) }
        guard let result = try? await PortScanner.scan(roots: owners, runner: runner, ownPID: ownPID, maxPIDs: Self.maxScannedPIDs)
        else { return nil }
        return SupervisorPortScan(ports: result.ports, skipped: result.skipped.count)
    }

    /// `rootPIDs(of:)` that says when it could not tell: nil when a live transport does not
    /// say which process it runs within `identityWait`, or when the tmux listing for the
    /// sessions open in a terminal fails. A transport that is gone, or a cold session, has none.
    func strictRoots(of sessions: [SessionInfo]) async -> [String: [Int32]]? {
        let transports = sessions.compactMap { session in registry.transport(session.id).map { (session.id, $0) } }
        var roots: [String: [Int32]] = [:]
        var late = false
        await withTaskGroup(of: (String, [Int32]?).self) { group in
            for (id, transport) in transports {
                group.addTask {
                    guard case .finished(let pid) = await BoundedWork.run(within: Self.identityWait, { await transport.identity()?.pid })
                    else { return (id, nil) }
                    return (id, pid.map { $0 > 0 ? [$0] : [] } ?? [])
                }
            }
            for await (id, pids) in group {
                if let pids { roots[id] = pids } else { late = true }
            }
        }
        guard !late else { return nil }
        let terminal = sessions.filter { $0.drive == .terminal && roots[$0.id] == nil }
        guard !terminal.isEmpty else { return roots }
        guard let listing = try? await tmux.execute(["list-panes", "-a", "-F", "#{session_name} #{pane_pid}"]) else { return nil }
        let panes = Self.panes(String(decoding: listing.stdout, as: UTF8.self))
        for session in terminal {
            roots[session.id] = Array((panes[session.name] ?? []).prefix(Self.maxRootPIDs))
        }
        return roots
    }
}
