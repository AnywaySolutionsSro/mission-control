import Foundation
import MCProtocol

/// The Git panel's requests and the session worktree lifecycle. Targets are resolved here,
/// never taken from the client: a session the host knows (or whose worktree it kept), or a
/// project the scan lists, matched exactly.
extension HostEngine {
    /// How often `maintain()` re-checks worktrees of ended sessions.
    public static let worktreeSweepInterval: TimeInterval = 10 * 60

    func gitStatus(_ target: GitTarget) async -> [ServerMessage] {
        switch gitPlace(target) {
        case .failure(.refused(let message)):
            return [.error(message)]
        case .success(let place):
            let repo: String? = if case .project(let path) = target { path } else { nil }
            return [.gitInfo(await git.info(
                target: target, directory: place.directory, worktreePath: place.worktree?.path, keptFor: repo))]
        }
    }

    func previewGitAction(_ target: GitTarget, _ action: GitAction) async -> [ServerMessage] {
        let place: GitService.Place
        switch gitPlace(target) {
        case .failure(.refused(let message)): return [.error(message)]
        case .success(let resolved): place = resolved
        }
        switch await git.preview(action, target: target, place: place) {
        case .failure(.refused(let message)): return [.error(message)]
        case .success(let preview): return [.gitActionPreview(preview)]
        }
    }

    func confirmGitAction(_ token: UUID) async -> [ServerMessage] {
        let pending: PendingGitAction
        switch await git.redeem(token) {
        case .failure(.refused(let message)): return [.error(message)]
        case .success(let redeemed): pending = redeemed
        }
        let place = try? gitPlace(pending.target).get()
        switch await git.execute(pending, place: place) {
        case .failure(.refused(let message)):
            return [.error(message)]
        case .success(let result):
            // A removed worktree's session is gone: its project's panel is what changed.
            let changed = pending.action == .removeWorktree ? GitTarget.project(path: pending.directory) : pending.target
            return [.gitActionResult(result)] + (await gitStatus(changed))
        }
    }

    /// The directory a target is read and acted on in.
    func gitPlace(_ target: GitTarget) -> Result<GitService.Place, GitServiceError> {
        switch target {
        case .session(let id):
            let live: SessionInfo?
            do {
                live = try session(id)
            } catch {
                return .failure(.refused("store failure"))
            }
            if let record = git.registry.record(for: id) {
                return .success(.init(directory: record.path, worktree: record, isLive: live != nil))
            }
            guard let live else { return .failure(.refused("unknown session")) }
            return .success(.init(directory: live.projectPath, worktree: nil, isLive: true))
        case .project(let path):
            guard let projects = scanProjects() else { return .failure(.refused("cannot scan projects")) }
            guard projects.contains(where: { $0.path == path }) else { return .failure(.refused("unknown project")) }
            return .success(.init(directory: path, worktree: nil, isLive: false))
        }
    }

    // MARK: Lifecycle

    /// Where a starting session runs: its new worktree, or the project itself.
    func checkout(for session: SessionInfo, isolation: SessionIsolation, title: String) async throws -> URL {
        guard isolation == .worktree else { return URL(fileURLWithPath: session.projectPath) }
        do {
            return URL(fileURLWithPath: try await git.createWorktree(
                sessionId: session.id, repoPath: session.projectPath, title: title))
        } catch {
            throw WorktreeFailure(message: error.message)
        }
    }

    struct WorktreeFailure: Error {
        let message: String
    }

    /// The directory the rules treat as the session's project: its worktree when it has one.
    func checkoutRoot(of session: SessionInfo) -> URL {
        URL(fileURLWithPath: git.worktreePath(of: session.id) ?? session.projectPath)
    }

    /// Settles worktrees of sessions that are gone. Skipped when the store cannot say
    /// which sessions live: a live session's worktree is never touched.
    func sweepWorktrees() async {
        let live: [SessionInfo]
        do {
            live = try store.sessions()
        } catch {
            log("host: not sweeping worktrees, the store failed: \(error)")
            return
        }
        await git.sweep(live: Set(live.map(\.id)))
    }
}

extension GitServiceError {
    var message: String {
        switch self {
        case .refused(let message): message
        }
    }
}
