import Foundation
import MCProtocol

/// Read tools over the project a run is about: its files, its git state and the images that
/// could be its logo. Offered only when the run has a project. A doctor run reads the files
/// with credential-like names hidden (`ProjectFiles.hidingAgentConfig`) and every line it
/// gets redacted (`doctorText`); in return it may open the project's `.claude/` and
/// `.mcp.json` (`ProjectFiles.openingAgentConfig`), whose JSON is shown with keys only.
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
        ) { input, files, context in
            guard let path = input["path"]?.stringValue else { return .failure(missingArguments) }
            let text = files.readFile(path, offset: int(input["offset"]), limit: int(input["limit"])).mapError(refusal)
            guard context.kind == .doctor else { return text }
            // Where the file really lies decides, so a link to a config file reads as one.
            let isConfig = (try? files.resolve(path).get()).map(isAgentConfig) ?? true
            return text.map { doctorText($0, line: isConfig ? numberedKeysOnly : ConfigRedactor.redactLine) }
        },
        tool(
            SupervisorTools.listDirectory, "List a directory in the project. Use \".\" for the root.",
            SupervisorTool.schema(["path": SupervisorTool.string], required: ["path"]), kinds: fileKinds
        ) { input, files, context in
            guard let path = input["path"]?.stringValue else { return .failure(missingArguments) }
            let text = files.listDirectory(path).mapError(refusal)
            return context.kind == .doctor ? text.map { doctorText($0) } : text
        },
        tool(
            SupervisorTools.search, "Find lines holding a literal text (case-insensitive) under a path in the project.",
            SupervisorTool.schema(["pattern": SupervisorTool.string, "path": SupervisorTool.string], required: ["pattern"]), kinds: fileKinds
        ) { input, files, context in
            guard let pattern = input["pattern"]?.stringValue else { return .failure(missingArguments) }
            let text = files.search(pattern, in: input["path"]?.stringValue).mapError(refusal)
            return context.kind == .doctor ? text.map { doctorSearch($0, pattern: pattern) } : text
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
                // The doctor's view opens agent config only here, where every tool redacts what it returns.
                return await run(input, context.kind == .doctor ? files.hidingAgentConfig.openingAgentConfig : files, context)
            })
    }

    // MARK: - A doctor run's text

    /// Text a file tool made, redacted line by line with what one line says about the
    /// next (`ConfigRedactor.redact(lines:with:)`), within the tool's own byte limit.
    static func doctorText(_ text: String, line: (String) -> String = ConfigRedactor.redactLine) -> String {
        let lines = ConfigRedactor.redact(lines: text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init), with: line)
        return SupervisorText.bounded(lines.joined(separator: "\n"), maxBytes: ProjectFiles.maxReadBytes)
    }

    /// Whether a path is agent config read with keys only (`ConfigRedactor.keysOnly`): a
    /// file whose name holds `.mcp.json`, or any file below a `.claude` folder that is not a
    /// script or Markdown by its extension (`HookCatalog.scriptExtensions`,
    /// `markdownExtensions`). Case is ignored. `agent_config` shows the allowlisted values.
    static func isAgentConfig(_ path: String) -> Bool {
        let parts = path.lowercased().split(separator: "/")
        guard let name = parts.last else { return false }
        if name.contains(".mcp.json") { return true }
        let kind = HookCatalog.fileExtension(String(name))
        return parts.dropLast().contains(".claude") && !HookCatalog.scriptExtensions.contains(kind) && !HookCatalog.markdownExtensions.contains(kind)
    }

    /// One numbered line of `read_file` (`     3<tab>text`) with its number kept and its
    /// text keys only. A line without a number is keys only whole.
    static func numberedKeysOnly(_ line: String) -> String {
        guard let tab = line.firstIndex(of: "\t"), line[..<tab].allSatisfy({ $0 == " " || $0.isNumber }) else { return ConfigRedactor.keysOnly(line) }
        return line[...tab] + ConfigRedactor.keysOnly(String(line[line.index(after: tab)...]))
    }

    private static let hitPrefix = try! NSRegularExpression(pattern: #":\d{1,9}: "#)

    /// One hit of a search (`file:line: text`), redacted; nil when the pattern no longer
    /// occurs in the redacted text, so a search can never confirm what a hidden value holds.
    ///
    /// The file is told from the line itself, so it errs towards config (keys only): a
    /// path that reads as agent config (`isAgentConfig`), a path that was cut ("…"), a line
    /// where `:<number>: ` occurs more than once (the file's name may hold one), or a line
    /// without it.
    static func doctorSearchLine(_ line: String, pattern: String) -> String? {
        let text = line as NSString
        let marks = hitPrefix.matches(in: line, range: NSRange(location: 0, length: text.length))
        let split = marks.first.map { $0.range.location + $0.range.length } ?? 0
        let path = text.substring(to: marks.first?.range.location ?? 0)
        let isConfig = marks.count != 1 || path.hasPrefix(SupervisorText.ellipsis) || isAgentConfig(path)
        let shown = (isConfig ? ConfigRedactor.keysOnly : ConfigRedactor.redactLine)(text.substring(from: split))
        return shown.range(of: pattern, options: .caseInsensitive) == nil ? nil : text.substring(to: split) + shown
    }

    /// A search's lines for a doctor run: each hit through `doctorSearchLine`, the hits it
    /// drops left out without a word, and the tool's own notes kept.
    static func doctorSearch(_ text: String, pattern: String) -> String {
        let notes: Set<String> = [ProjectFiles.searchStopped, noMatches]
        let lines = text.split(separator: "\n").map(String.init).compactMap { line in
            notes.contains(line) ? line : doctorSearchLine(line, pattern: pattern)
        }
        return lines.isEmpty ? noMatches : SupervisorText.bounded(lines.joined(separator: "\n"), maxBytes: ProjectFiles.maxReadBytes)
    }

    static let noMatches = "(no matches)"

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
