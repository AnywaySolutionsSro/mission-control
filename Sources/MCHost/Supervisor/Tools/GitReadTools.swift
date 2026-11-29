import Foundation
import MCProtocol

/// Read-only git over the run's project: history, one commit, a branch against its base,
/// branches and worktrees (`SupervisorGit`, through the run's `SupervisorGitReading`).
/// Committed work only. Everything returned was written by the repository: the agent fences
/// it as untrusted.
enum GitReadTools {
    static let log = "git_log"
    static let show = "git_show"
    static let diff = "git_diff"
    static let branches = "git_branches"
    static let worktrees = "git_worktrees"
    /// Sessions asked for their working directory by one `git_worktrees` call.
    static let maxSessions = 512
    static let noGit = ToolRefusal("refused: no project with git is attached, so nothing can be read")

    static let group = SupervisorToolGroup(
        name: "git", tools: all,
        guidance: "Use \(log), \(show), \(diff), \(branches) and \(worktrees) for committed history. Uncommitted work is not "
            + "shown. File content is shown one path at a time.")

    private static let path = SupervisorTool.string("One file, relative to the project root. A name listed in quotes cannot be passed")
    /// Every kind but the doctor, which reads no git (spec §15.1).
    private static let everyKind: Set<SupervisorRunKind> = [.summary, .ideas, .chat]

    static let all: [SupervisorTool] = [
        tool(
            log, "Commits, newest first: id, date, author, subject.",
            ["ref": SupervisorTool.string("Branch, tag or commit; default HEAD"),
             "since": SupervisorTool.string("Only commits this ref lacks"), "path": path,
             "limit": SupervisorTool.integer("At most 50; default 20"), "skip": SupervisorTool.integer("At most 1000")],
            kinds: everyKind
        ) { input, git, _ in
            await git.log(
                ref: input["ref"]?.stringValue, since: input["since"]?.stringValue, path: input["path"]?.stringValue,
                limit: ProjectReadTools.int(input["limit"]), skip: ProjectReadTools.int(input["skip"]))
        },
        tool(
            show, "One commit: author, date, message and the files it touched with line counts. With a path: its patch of that file.",
            ["commit": SupervisorTool.string("Branch, tag or commit"), "path": path], required: ["commit"]
        ) { input, git, _ in
            guard let commit = input["commit"]?.stringValue else { return .failure(.badRef) }
            return await git.show(commit: commit, path: input["path"]?.stringValue)
        },
        tool(
            diff,
            "What HEAD changed since it left a base branch: files with line counts. With a path: the patch of that file. "
                + "Committed work only.",
            ["base": SupervisorTool.string("Branch, tag or commit to compare HEAD with"), "path": path], required: ["base"]
        ) { input, git, _ in
            await git.diff(base: input["base"]?.stringValue, path: input["path"]?.stringValue)
        },
        tool(branches, "Local branches, newest first: upstream, ahead and behind, last commit.") { _, git, _ in
            await git.branches()
        },
        tool(
            worktrees, "Worktrees with a branch checked out: path, branch, head and the session working there.", kinds: [.chat]
        ) { _, git, context in
            var owners: [String: String] = [:]
            for session in context.sessions.prefix(maxSessions) {
                guard let directory = await context.app.sessionDirectory(session.id), owners[directory] == nil else { continue }
                owners[directory] = session.displayName
            }
            return await git.worktrees(home: context.home, owners: owners)
        },
    ]

    /// A tool that starts git in the run's project. Without a project or without git it
    /// refuses; an argument of the wrong type refuses too, instead of reading as absent.
    private static func tool(
        _ name: String, _ description: String, _ properties: [String: JSONValue] = [:], required: [String] = [],
        kinds: Set<SupervisorRunKind> = [.ideas, .chat],
        _ run: @escaping @Sendable (JSONValue, SupervisorGit, ToolContext) async -> Result<String, SupervisorGit.Failure>
    ) -> SupervisorTool {
        SupervisorTool(
            name: name, description: description, inputSchema: SupervisorTool.schema(properties, required: required),
            kinds: kinds, needsProject: true, cost: .subprocess,
            handler: .read { input, context in
                guard let files = context.files, let reader = context.git else { return .failure(noGit) }
                guard isWellFormed(input) else { return .failure(ProjectReadTools.missingArguments) }
                let git = SupervisorGit(git: reader, root: URL(fileURLWithPath: files.root))
                return await run(input, git, context).mapError { ToolRefusal($0.message) }
            })
    }

    /// Whether every text argument given is a string and every number a number (null reads as absent).
    static func isWellFormed(_ input: JSONValue) -> Bool {
        let texts = ["ref", "since", "path", "commit", "base"].compactMap { input[$0] }.filter { $0 != .null }
        let numbers = ["limit", "skip"].compactMap { input[$0] }.filter { $0 != .null }
        return texts.allSatisfy { $0.stringValue != nil } && numbers.allSatisfy { if case .number = $0 { true } else { false } }
    }
}
