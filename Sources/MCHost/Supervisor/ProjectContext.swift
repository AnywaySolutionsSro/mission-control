import Foundation
import MCProtocol

/// What the host gathers about a project before a run, all bounded. Every string here comes
/// from the repository or from sessions and is untrusted.
struct ProjectContext: Equatable, Sendable {
    static let maxCommits = 30
    static let maxLineBytes = 200
    static let maxSessions = 20
    static let maxExcerpts = 20
    static let maxExcerptBytes = 500

    var branch: String?
    var headSha: String?
    var commits: [String] = []
    var sessions: [String] = []
    var timeline: [String] = []
}

/// Gathers `ProjectContext`: git runs through `HardenedGit` (an argument array, never a
/// shell, and no program the repository's own config or attributes name).
struct ProjectContextGatherer: Sendable {
    let runner: any ProcessRunning
    /// The host's git (`GitTools`), which `runner` runs.
    let tools: GitTools

    func gather(repo: URL, sessions: [SessionInfo], timeline: [String]) async -> ProjectContext {
        var context = ProjectContext()
        context.branch = await git(repo, ["rev-parse", "--verify", "--abbrev-ref", "HEAD"]).first
            .map { SupervisorText.line($0, maxBytes: 100) }
        context.headSha = await git(repo, ["rev-parse", "--verify", "HEAD"]).first.flatMap(Self.sha)
        context.commits = await git(repo, [
            "log", "-n", String(ProjectContext.maxCommits), "--no-color", "--date=short", "--format=%h %ad %s",
        ]).prefix(ProjectContext.maxCommits).map { SupervisorText.line($0, maxBytes: ProjectContext.maxLineBytes) }
        context.sessions = sessions.sorted { $0.lastActivity > $1.lastActivity }.prefix(ProjectContext.maxSessions)
            .map { session in
                let title = SupervisorText.line(session.title ?? session.task ?? session.name, maxBytes: ProjectContext.maxLineBytes)
                return "\(title) [\(session.status.rawValue), \(session.agent.rawValue)]"
            }
        context.timeline = timeline.prefix(ProjectContext.maxExcerpts)
            .map { SupervisorText.clean($0, maxBytes: ProjectContext.maxExcerptBytes) }
        return context
    }

    /// The output lines of a successful git command; none on any failure.
    private func git(_ repo: URL, _ command: [String]) async -> [String] {
        let git = HardenedGit(runner: runner, tools: tools)
        guard let result = try? await git.run(command, in: repo.path), result.status == 0 else { return [] }
        return String(decoding: result.stdout, as: UTF8.self).split(separator: "\n").map(String.init)
    }

    /// A full hexadecimal object name (SHA-1 or SHA-256), else nil.
    static func sha(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard [40, 64].contains(trimmed.count), trimmed.allSatisfy(\.isHexDigit) else { return nil }
        return trimmed.lowercased()
    }
}
