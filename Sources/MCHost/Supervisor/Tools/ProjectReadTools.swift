import Foundation
import MCProtocol

/// Read tools over the project a run is about: its files, its git state and the images that
/// could be its logo. Offered only when the run has a project. A doctor run reads the files
/// with agent config and credential-like names hidden (`ProjectFiles.hidingAgentConfig`).
enum ProjectReadTools {
    static let gitStatus = "git_status"
    static let findLogos = "find_project_logos"
    static let maxListedCommits = 8
    static let maxListedLogos = 12
    static let missingArguments = ToolRefusal("unknown tool or missing arguments")
    /// The kinds that read a project's files: every kind, named.
    static let fileKinds: Set<SupervisorRunKind> = SupervisorRunKind.projectKinds.union([.doctor])

    static let group = SupervisorToolGroup(
        name: "project", tools: all,
        guidance: "Paths are relative to the project root. Files that look like secrets, and git's own data, are "
            + "refused by name: say so instead of guessing what they hold.")

    static let all: [SupervisorTool] = [
        tool(
            SupervisorTools.readFile, "Read lines of a text file in the project. Paths are relative to the project root.",
            SupervisorTool.schema(
                ["path": SupervisorTool.string, "offset": SupervisorTool.integer("First line, 1-based"),
                 "limit": SupervisorTool.integer("At most 400 lines")],
                required: ["path"]), kinds: fileKinds
        ) { input, files, _ in
            guard let path = input["path"]?.stringValue else { return .failure(missingArguments) }
            return files.readFile(path, offset: int(input["offset"]), limit: int(input["limit"])).mapError(refusal)
        },
        tool(
            SupervisorTools.listDirectory, "List a directory in the project. Use \".\" for the root.",
            SupervisorTool.schema(["path": SupervisorTool.string], required: ["path"]), kinds: fileKinds
        ) { input, files, _ in
            guard let path = input["path"]?.stringValue else { return .failure(missingArguments) }
            return files.listDirectory(path).mapError(refusal)
        },
        tool(
            SupervisorTools.search, "Find lines holding a literal text (case-insensitive) under a path in the project.",
            SupervisorTool.schema(["pattern": SupervisorTool.string, "path": SupervisorTool.string], required: ["pattern"]), kinds: fileKinds
        ) { input, files, _ in
            guard let pattern = input["pattern"]?.stringValue else { return .failure(missingArguments) }
            return files.search(pattern, in: input["path"]?.stringValue).mapError(refusal)
        },
        tool(
            gitStatus, "The project's git state: branch, head, upstream, changed files and recent commits.",
            SupervisorTool.schema(), kinds: [.chat], cost: .external
        ) { _, _, context in
            guard let info = await context.app.git(context.projectPath) else {
                return .failure(ToolRefusal("git state is not available"))
            }
            return .success(describe(info))
        },
        tool(
            findLogos,
            "Search the project for images that could be its logo (app icons, logo*, icon*, favicon*, apple-touch-icon, "
                + "images the README shows). Returns their paths, best match first. Sets nothing.",
            SupervisorTool.schema(), kinds: [.chat]
        ) { _, files, _ in
            let paths = LogoFinder(files: files).find(limit: maxListedLogos).map(\.relativePath)
            return .success(paths.isEmpty ? "(no usable logo images found)" : paths.joined(separator: "\n"))
        },
    ]

    /// A tool that needs the run's project; without one it refuses (and is never offered).
    private static func tool(
        _ name: String, _ description: String, _ schema: JSONValue, kinds: Set<SupervisorRunKind>,
        cost: SupervisorTool.Cost = .none, _ run: @escaping @Sendable (JSONValue, ProjectFiles, ToolContext) async -> Result<String, ToolRefusal>
    ) -> SupervisorTool {
        SupervisorTool(
            name: name, description: description, inputSchema: schema, kinds: kinds, needsProject: true, cost: cost,
            handler: .read { input, context in
                guard let files = context.files else {
                    return .failure(ToolRefusal("refused: no project is attached, so nothing can be read"))
                }
                return await run(input, context.kind == .doctor ? files.hidingAgentConfig : files, context)
            })
    }

    private static func refusal(_ failure: ProjectFiles.Failure) -> ToolRefusal {
        ToolRefusal(failure.message)
    }

    static func int(_ value: JSONValue?) -> Int? {
        guard case .number(let number)? = value, number.isFinite, abs(number) < 1e9 else { return nil }
        return Int(number)
    }

    static func describe(_ info: GitInfo) -> String {
        if let problem = info.problem {
            return "git cannot be read: " + SupervisorText.line(problem, maxBytes: 200)
        }
        var lines = [
            "branch: " + SupervisorText.line(info.branch ?? "(detached)", maxBytes: 200),
            "head: " + SupervisorText.line(info.headSha ?? "unknown", maxBytes: 64),
            "upstream: " + SupervisorText.line(info.upstream ?? "none", maxBytes: 200) + " (ahead \(info.ahead), behind \(info.behind))",
            "changed files: \(info.changedFiles)",
            "recent commits:",
        ]
        lines += info.commits.prefix(maxListedCommits).map { commit in
            SupervisorText.line(commit.sha + " " + commit.subject, maxBytes: 200)
        }
        if let pull = info.pullRequest {
            lines.append("pull request: #\(pull.number) " + SupervisorText.line(pull.title, maxBytes: 200))
        }
        return lines.joined(separator: "\n")
    }
}
