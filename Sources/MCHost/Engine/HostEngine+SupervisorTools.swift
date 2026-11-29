import Foundation
import MCProtocol

/// What the supervisor's read tools may ask the engine (`SupervisorAppAccess`). Reads only.
extension HostEngine {
    /// Messages of one session handed to `read_session_timeline`.
    static let supervisorTimelineMessages = 12

    public func supervisorUsage() -> SubscriptionUsage? {
        usage
    }

    /// The git state of a project the scan lists; nil for any other path.
    public func supervisorGit(projectPath: String) async -> GitInfo? {
        guard case .gitInfo(let info)? = await gitStatus(.project(path: projectPath)).first else { return nil }
        return info
    }

    /// A listed project's git state without its GitHub part (no `gh` runs); nil for any
    /// other path.
    public func supervisorGitState(projectPath: String) async -> GitInfo? {
        let target = GitTarget.project(path: projectPath)
        guard case .success(let place) = gitPlace(target) else { return nil }
        return await git.info(
            target: target, directory: place.directory, worktreePath: nil, keptFor: projectPath, readsGitHub: false)
    }

    /// The artifacts of a session the host runs; nil for any other id.
    public func supervisorArtifacts(sessionId: String) async -> [ArtifactInfo]? {
        let replies = await artifactReplies(.listArtifacts(sessionId: sessionId), client: ArtifactService.sharedClient)
        guard case .artifacts(_, let items)? = replies?.first else { return nil }
        return items
    }

    /// The latest messages of a session the host runs, raw; none without a timeline service.
    public func supervisorTimeline(sessionId: String) async -> [String] {
        guard let timeline, let session = try? session(sessionId) else { return [] }
        return await timeline.excerpts(of: session, limit: Self.supervisorTimelineMessages)
    }

    /// The worktree of a session that has one; nil for any other id.
    public func supervisorSessionDirectory(sessionId: String) -> String? {
        git.worktreePath(of: sessionId)
    }

    /// Whether the Studio is at a quiet moment (spec §16.1), as housekeeping decides it: no
    /// session working, a 1-minute load per core under `HousekeepingSchedule.quietLoadPerCore`
    /// and a calm thermal state. Sessions that cannot be read count as working.
    public func supervisorIsQuiet() -> Bool {
        guard let sessions = try? store.sessions(), !sessions.contains(where: { $0.status == .working }) else { return false }
        return housekeeping.probe.loadPerCore() < HousekeepingSchedule.quietLoadPerCore && housekeeping.probe.thermalIsCalm()
    }

    /// Whether a scheduled housekeeping run is in progress.
    public func supervisorHeavyWork() -> Bool {
        housekeeping.running != nil
    }

    /// The home folder's volume; nil before housekeeping knows the home folder, or when the
    /// system does not say.
    public func supervisorVolume() -> (total: Int64, free: Int64)? {
        housekeeping.home.isEmpty ? nil : housekeeping.volume(housekeeping.home)
    }

    /// The agents' CLIs as the inventory last reported them, for the doctor's check-up.
    public func supervisorAgents() -> [AgentStatus] {
        lifecycleRuntime.inventory
    }

    /// The catalog of the agent's most recently active session whose catalog the host holds:
    /// the agent's last known commands, models and efforts. Nil when no such session is listed,
    /// or the sessions cannot be read.
    public func supervisorCatalog(agent: AgentKind) -> SessionCatalog? {
        guard let listed = try? store.sessions() else { return nil }
        return listed.filter { $0.agent == agent && compose.catalogs[$0.id] != nil }
            .max { ($0.lastActivity, $0.id) < ($1.lastActivity, $1.id) }
            .flatMap { compose.catalogs[$0.id] }
    }

    /// The session's messages as the supervisor's own wiring reads them; none without one.
    public func supervisorReads(sessionId: String) async -> [String] {
        await supervisor?.app.sessionTimeline(sessionId) ?? []
    }
}

extension SupervisorAppAccess {
    /// Reads through the engine `engine()` gives, which may be gone (then: nothing). The
    /// Studio's health and ports start their processes through `studio`; it has no default.
    public static func reading(
        _ engine: @escaping @Sendable () -> HostEngine?, studio: SupervisorStudioSources
    ) -> SupervisorAppAccess {
        var access = SupervisorAppAccess(
            usage: { await engine()?.supervisorUsage() },
            git: { await engine()?.supervisorGit(projectPath: $0) },
            artifacts: { await engine()?.supervisorArtifacts(sessionId: $0) },
            sessionTimeline: { await engine()?.supervisorTimeline(sessionId: $0) ?? [] },
            leftovers: { await engine()?.supervisorLeftovers() },
            diskUsage: { await engine()?.supervisorDiskUsage(path: $0, depth: $1) },
            changes: { await engine()?.supervisorChanges(sessionId: $0, base: $1) },
            fileDiff: { await engine()?.supervisorFileDiff(sessionId: $0, path: $1, base: $2) },
            artifactText: { await engine()?.supervisorArtifactText(sessionId: $0, relativePath: $1, maxBytes: $2) })
        access.sessionDirectory = { await engine()?.supervisorSessionDirectory(sessionId: $0) }
        access.gitState = { await engine()?.supervisorGitState(projectPath: $0) }
        access.quiet = { await engine()?.supervisorIsQuiet() ?? false }
        access.volume = { await engine()?.supervisorVolume() }
        access.housekeepingReport = { await engine()?.lastReport() }
        access.heavyWork = { await engine()?.supervisorHeavyWork() ?? false }
        access.agents = { await engine()?.supervisorAgents() ?? [] }
        access.sessionState = { await engine()?.supervisorSessionState(sessionId: $0) }
        access.sessionActivity = { await engine()?.supervisorSessionActivity(sessionId: $0, limit: $1) ?? [] }
        access.catalog = { await engine()?.supervisorCatalog(agent: $0) }
        access.reviewOpenedAt = { engine()?.reviewOpenings.date(for: $0) }
        access.health = { await engine()?.supervisorHealth(sessionIds: $0, using: studio) }
        access.ports = { await engine()?.supervisorPorts(sessionIds: $0, using: studio) }
        access.sessionWork = { await engine()?.supervisorSessionWork(sessionId: $0) }
        access.sessionGit = { await engine()?.supervisorSessionGit(sessionId: $0) }
        access.attentionFacts = {
            await engine()?.supervisorAttentionFacts() ?? SupervisorAttentionFacts(now: Date(), working: [:])
        }
        return access
    }
}
