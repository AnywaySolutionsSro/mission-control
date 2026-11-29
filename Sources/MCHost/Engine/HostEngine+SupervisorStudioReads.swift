import Darwin
import Foundation
import MCProtocol

/// What the supervisor's Studio reads may start: `ps`, `sysctl` and `vm_stat` for a health
/// sample, `ps` and `lsof` for a port scan, each through `runner` (argument arrays, bounded
/// output, each run with the runner's own timeout). Without a runner neither read is
/// available. `ownPID` is the app itself: a port scan never looks under it.
public struct SupervisorStudioSources: Sendable {
    public let runner: (any ProcessRunning)?
    public let ownPID: Int32

    public init(runner: (any ProcessRunning)?, ownPID: Int32 = getpid()) {
        self.runner = runner
        self.ownPID = ownPID
    }

    /// No runner: health and ports are not available.
    public static let none = SupervisorStudioSources(runner: nil)

    /// The app's own: a `SystemProcessRunner` with the port scanner's timeout and output cap
    /// for every run (5 s and 1 MiB).
    public static func live() -> SupervisorStudioSources {
        SupervisorStudioSources(runner: SystemProcessRunner(timeout: PortScanner.timeout, outputLimit: PortScanner.outputLimit))
    }
}

/// What the supervisor's `studio_health` and `session_ports` ask the engine. Reads only: one
/// health sample, or one port scan, per call, through the given sources. Neither sends a
/// session anything or starts an agent; the session's processes come from what the engine
/// already holds (`rootPIDs(of:)`).
extension HostEngine {
    /// At most this many processes are handed to one `lsof` for a port scan of every session.
    static let maxScannedPIDs = 4_096

    /// One fresh health sample (`HealthSampler`): CPU, memory, the home folder's volume
    /// (`supervisorVolume`), the thermal state and each session's load. Nil without a runner.
    public func supervisorHealth(using sources: SupervisorStudioSources) async -> StudioHealth? {
        guard let runner = sources.runner else { return nil }
        let volume = supervisorVolume().map { (free: UInt64(max($0.free, 0)), total: UInt64(max($0.total, 0))) }
        let sampler = HealthSampler(
            runner: runner, tools: HealthSampler.Tools(), home: Self.noHome, sessions: { await self.healthSessions() },
            clock: clock, diskSpace: { volume })
        return await sampler.sample()
    }

    /// The ports the processes of one session (`sessionId`), or of every session (nil), listen
    /// on: one `ps` and one `lsof` over all of them, never under the app itself. Sessions
    /// without processes have none, and with no processes at all nothing is started. Nil
    /// without a runner, when the sessions cannot be read, or when `ps` or `lsof` fails.
    public func supervisorPorts(sessionId: String?, using sources: SupervisorStudioSources) async -> [SessionPort]? {
        guard let runner = sources.runner, let sessions = scannedSessions(sessionId) else { return nil }
        let roots = await rootPIDs(of: sessions).filter { !$0.value.isEmpty }
        guard !roots.isEmpty else { return [] }
        do {
            let table = try await Self.scanOutput(runner, PortScanner.ps, ["-A", "-o", "pid=,ppid="], emptyStatus: nil)
            let tree = ProcessTree(psOutput: table)
            let trees = Self.processTrees(sessions.map(\.id), roots: roots, tree: tree, ownPID: sources.ownPID)
            let pids = Array(Set(trees.flatMap(\.pids))).sorted()
            guard !pids.isEmpty else { return [] }
            let listing = try await Self.scanOutput(runner, PortScanner.lsof, PortScanner.lsofArguments(pids: pids), emptyStatus: 1)
            let listeners = ListenerParser.parse(listing)
            return trees.flatMap { PortFilter.ports(sessionId: $0.id, listeners: listeners, pids: Set($0.pids)) }
        } catch {
            return nil
        }
    }

    /// The session named, or every session; nil when the store cannot be read.
    private func scannedSessions(_ sessionId: String?) -> [SessionInfo]? {
        guard let sessions = try? store.sessions() else { return nil }
        return sessionId.map { id in sessions.filter { $0.id == id } } ?? sessions
    }

    /// Each session's process tree (`ProcessTree.descendants`), in `ids`' order, until
    /// `maxScannedPIDs` processes are taken; sessions after that are not scanned.
    static func processTrees(
        _ ids: [String], roots: [String: [Int32]], tree: ProcessTree, ownPID: Int32
    ) -> [(id: String, pids: [Int32])] {
        var trees: [(id: String, pids: [Int32])] = []
        var taken = 0
        for id in ids {
            guard let sessionRoots = roots[id] else { continue }
            let pids = tree.descendants(of: sessionRoots, excluding: ownPID)
            guard !pids.isEmpty else { continue }
            guard taken + pids.count <= maxScannedPIDs else { break }
            taken += pids.count
            trees.append((id, pids))
        }
        return trees
    }

    /// The command's stdout. `emptyStatus` means "nothing found" (`lsof` exits 1 when no
    /// file matches); any other non-zero status is an error.
    private static func scanOutput(
        _ runner: any ProcessRunning, _ executable: URL, _ args: [String], emptyStatus: Int32?
    ) async throws -> String {
        let result = try await runner.run(executable, args, stdin: nil)
        if result.status == 0 { return String(decoding: result.stdout, as: UTF8.self) }
        if result.status == emptyStatus { return "" }
        throw PortScanError.commandFailed(executable.lastPathComponent + " exited with \(result.status)")
    }
}
