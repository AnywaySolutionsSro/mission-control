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

    /// The session's messages as the supervisor's own wiring reads them; none without one.
    public func supervisorReads(sessionId: String) async -> [String] {
        await supervisor?.app.sessionTimeline(sessionId) ?? []
    }
}

extension SupervisorAppAccess {
    /// Reads through the engine `engine()` gives, which may be gone (then: nothing).
    public static func reading(_ engine: @escaping @Sendable () -> HostEngine?) -> SupervisorAppAccess {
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
        return access
    }
}
