import Foundation
import MCProtocol

/// Read tools over a session's work: what it changed, one changed file's diff, the text of
/// an artifact it produced, and the pull request of the project's branch. Chat runs only.
///
/// Nothing here runs git or `gh` itself. Changes and diffs come from the app's own review,
/// artifacts from `ArtifactService`, and the pull request from the Git panel's own status
/// read, all through `SupervisorAppAccess`. The three session tools start git, so each
/// costs one of the run's git commands; the status read also asks GitHub through `gh`, so
/// `pull_request` costs one of the run's GitHub reads, like `git_status`. Every name, title and line was written by a
/// session, a repository or GitHub: it is cleaned and bounded here, and the agent fences it.
enum ReviewReadTools {
    static let sessionChanges = "session_changes"
    static let sessionDiff = "session_diff"
    static let readArtifact = "read_artifact"
    static let pullRequest = "pull_request"

    /// Files listed by `session_changes`.
    static let maxFiles = 200
    static let maxChangesBytes = 12 << 10
    static let maxDiffBytes = 24 << 10
    static let maxArtifactBytes = 16 << 10
    /// Check names listed by `pull_request`.
    static let maxChecks = 50
    static let maxPullBytes = 6 << 10
    /// Bytes kept of one path in a listing.
    static let maxListedPathBytes = 400
    /// Bytes kept of a title, a check's name or a reason.
    static let maxNameBytes = 200
    static let maxCheckNameBytes = 120

    static let unknownBase = ToolRefusal("refused: base must be sessionStart, head or upstream")
    static let invalidPath = ToolRefusal("refused: give the path as session_changes or list_artifacts printed it")
    static let notAnArtifact = ToolRefusal(
        "refused: not a text artifact of this session that fits (binary files, folders, secrets and unlisted paths are never read)")
    static let binaryDiff = ToolRefusal("binary file, not shown")
    static let diffTooLarge = ToolRefusal("the diff is too large to show")
    static let noGit = ToolRefusal("git state is not available")

    static let group = SupervisorToolGroup(
        name: "review", tools: all,
        guidance: "A session's changes may live in its own worktree: use \(sessionChanges) and \(sessionDiff), not "
            + "\(SupervisorTools.readFile), to see them. Each call of these two and of \(readArtifact) counts as one of "
            + "the run's git commands: read the files that matter, not all of them. \(pullRequest) asks GitHub, which a "
            + "run may do twice in all.")

    private static let sessionId = SupervisorTool.string("A session id from list_sessions")
    private static let base = SupervisorTool.string(
        "What to compare with: sessionStart (the default: since the session started), head (uncommitted work) or upstream")

    static let all: [SupervisorTool] = [
        tool(
            sessionChanges, "List the files a session changed, in its own worktree when it has one: status, path, lines added and removed.",
            ["sessionId": sessionId, "base": base], required: ["sessionId"]
        ) { input, context in
            guard let session = AppReadTools.session(input, context) else { return .failure(AppReadTools.unknownSession) }
            guard let base = reviewBase(input) else { return .failure(unknownBase) }
            guard let list = await context.app.changes(session.id, base) else { return .failure(AppReadTools.unknownSession) }
            if let error = list.error {
                return .failure(ToolRefusal("the changes cannot be read: " + SupervisorText.line(error, maxBytes: maxNameBytes)))
            }
            return .success(describe(list))
        },
        tool(
            sessionDiff, "Read the diff of one file a session changed. Files that look like secrets, binary files and very large diffs are refused.",
            ["sessionId": sessionId, "path": SupervisorTool.string("A path from session_changes"), "base": base],
            required: ["sessionId", "path"]
        ) { input, context in
            guard let session = AppReadTools.session(input, context) else { return .failure(AppReadTools.unknownSession) }
            guard let path = path(input, maxBytes: ReviewLimits.maxPathBytes) else { return .failure(invalidPath) }
            guard let base = reviewBase(input) else { return .failure(unknownBase) }
            guard let diff = await context.app.fileDiff(session.id, path, base) else { return .failure(AppReadTools.unknownSession) }
            return describe(diff)
        },
        tool(
            readArtifact, "Read a text file a session produced (a report, a plan). Only files list_artifacts lists; never binary files or secrets.",
            ["sessionId": sessionId, "path": SupervisorTool.string("A path from list_artifacts")], required: ["sessionId", "path"]
        ) { input, context in
            guard let session = AppReadTools.session(input, context) else { return .failure(AppReadTools.unknownSession) }
            guard let path = path(input, maxBytes: ArtifactLimits.maxPathBytes) else { return .failure(invalidPath) }
            guard let text = await context.app.artifactText(session.id, path, maxArtifactBytes) else { return .failure(notAnArtifact) }
            return .success(SupervisorText.clean(text, maxBytes: maxArtifactBytes))
        },
        tool(
            pullRequest, "The pull request of the project's current branch, as the Git panel shows it: state, review, mergeability and CI checks.",
            needsProject: true, cost: .external
        ) { _, context in
            guard let info = await context.app.git(context.projectPath) else { return .failure(noGit) }
            return .success(describe(pullRequest: info))
        },
    ]

    private static func tool(
        _ name: String, _ description: String, _ properties: [String: JSONValue] = [:], required: [String] = [],
        needsProject: Bool = false, cost: SupervisorTool.Cost = .subprocess,
        _ run: @escaping @Sendable (JSONValue, ToolContext) async -> Result<String, ToolRefusal>
    ) -> SupervisorTool {
        SupervisorTool(
            name: name, description: description, inputSchema: SupervisorTool.schema(properties, required: required),
            kinds: [.chat], needsProject: needsProject, cost: cost, handler: .read(run))
    }

    // MARK: - Input

    /// The base the input names: `sessionStart` when it names none, nil for anything that is
    /// not exactly one of the three names.
    static func reviewBase(_ input: JSONValue) -> ReviewBase? {
        switch input["base"] {
        case nil, .null?: .sessionStart
        case .string(let name)?: ReviewBase(rawValue: name)
        default: nil
        }
    }

    /// The path the input names, when it is 1 to `maxBytes` bytes of visible text on one line.
    /// A listing prints a path cleaned, so one with hidden characters cannot be asked for.
    static func path(_ input: JSONValue, maxBytes: Int) -> String? {
        guard let path = input["path"]?.stringValue, !path.isEmpty, path.utf8.count <= maxBytes,
              !SupervisorText.hasHiddenScalars(path), !path.contains(where: { $0.isNewline || $0 == "\t" })
        else { return nil }
        return path
    }

    // MARK: - Changes

    /// The header, then one line per file: status letter, path (the old one first for a
    /// rename), lines added and removed. At most `maxFiles` files and `maxChangesBytes`
    /// bytes; a last line counts the files left out.
    static func describe(_ list: ChangeList) -> String {
        let total = max(list.totalFiles, list.files.count)
        let counted = total == 0 ? "no files" : total == 1 ? "1 file" : "\(total) files"
        let commit = list.baseCommit.map { " (base " + SupervisorText.line($0, maxBytes: 64) + ")" } ?? ""
        var lines = [counted + " changed " + since(list.base) + commit]
        // Room for the header and the "more" line, which are host-made and short.
        var budget = maxChangesBytes - lines[0].utf8.count - 64
        for file in list.files.prefix(maxFiles) {
            let line = describe(file)
            budget -= line.utf8.count + 1
            guard budget >= 0 else { break }
            lines.append(line)
        }
        let shown = lines.count - 1
        if shown < total { lines.append("… \(total - shown) more") }
        return lines.joined(separator: "\n")
    }

    private static func since(_ base: ReviewBase) -> String {
        switch base {
        case .head: "since the last commit"
        case .sessionStart: "since the session started"
        case .upstream: "since the branch left its upstream"
        }
    }

    private static func describe(_ file: ChangedFile) -> String {
        var line = file.status.letter + " "
        if let old = file.oldPath { line += SupervisorText.line(old, maxBytes: maxListedPathBytes) + " → " }
        line += SupervisorText.line(file.path, maxBytes: maxListedPathBytes)
        if file.added != nil || file.removed != nil { line += " +\(file.added ?? 0) −\(file.removed ?? 0)" }
        if file.binary { line += " (binary)" }
        if file.tooLarge { line += " (too large)" }
        return line
    }

    // MARK: - One file's diff

    /// The hunks as unified text, at most `maxDiffBytes` bytes, after the review's note in
    /// brackets (something left out, a change of mode only). What the review refuses (a sensitive, unknown,
    /// binary or oversized file) stays refused.
    static func describe(_ diff: FileDiff) -> Result<String, ToolRefusal> {
        if let refusal = diff.refusal {
            return .failure(ToolRefusal("refused: " + SupervisorText.line(refusal, maxBytes: maxNameBytes)))
        }
        if diff.binary { return .failure(binaryDiff) }
        if diff.tooLarge { return .failure(diffTooLarge) }
        var lines = diff.note.map { ["(" + SupervisorText.line($0, maxBytes: maxNameBytes) + ")"] } ?? []
        // Without hunks the note is the answer (a mode change); "no differences" is for none.
        guard !diff.hunks.isEmpty else { return .success(lines.first ?? "(no differences)") }
        var bytes = 0
        // Stops once there is more than the limit: the rest would be cut anyway.
        hunks: for hunk in diff.hunks {
            for line in [oneLine(hunk.header)] + hunk.lines.map(describe) {
                lines.append(line)
                bytes += line.utf8.count + 1
                if bytes > maxDiffBytes { break hunks }
            }
        }
        return .success(SupervisorText.clean(lines.joined(separator: "\n"), maxBytes: maxDiffBytes))
    }

    private static func describe(_ line: DiffHunkLine) -> String {
        let marker = switch line.kind {
        case .context: " "
        case .added: "+"
        case .removed: "-"
        case .noNewline: "\\"
        }
        return marker + oneLine(line.text)
    }

    /// `text` with every line break a space, so a line cannot start another line of the
    /// diff. Indentation is kept.
    private static func oneLine(_ text: String) -> String {
        text.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline).joined(separator: " ")
    }

    // MARK: - The pull request

    /// The pull request as the Git panel's status read reports it, in at most `maxPullBytes` bytes: number
    /// and title, state, review and mergeability, the checks counted by state, and the names
    /// of at most `maxChecks` failed and pending checks.
    static func describe(pullRequest info: GitInfo) -> String {
        if let problem = info.problem {
            return "git cannot be read: " + SupervisorText.line(problem, maxBytes: maxNameBytes)
        }
        guard let pull = info.pullRequest else {
            guard info.github != .available else { return "no pull request for this branch" }
            let why = info.githubProblem.map { " (" + SupervisorText.line($0, maxBytes: maxNameBytes) + ")" } ?? ""
            return "GitHub is not available: " + info.github.rawValue + why
        }
        var lines = [
            "pull request #\(pull.number): " + SupervisorText.line(pull.title, maxBytes: maxNameBytes),
            "state: \(pull.state.rawValue) · review: \(words(pull.reviewDecision)) · \(words(pull.mergeable))",
        ]
        let states: [CheckState] = [.passed, .failed, .pending, .skipped, .unknown]
        let counts = Dictionary(grouping: info.checks, by: \.state).mapValues(\.count)
        let counted = states.compactMap { state in counts[state].map { "\($0) \(state.rawValue)" } }
        lines.append("checks: " + (counted.isEmpty ? "none" : counted.joined(separator: ", ")))
        var left = maxChecks
        for state in [CheckState.failed, .pending] {
            let names = Array(info.checks.lazy.filter { $0.state == state }.prefix(left))
                .map { SupervisorText.line($0.name, maxBytes: maxCheckNameBytes) }
            let more = (counts[state] ?? 0) - names.count
            left -= names.count
            guard !names.isEmpty || more > 0 else { continue }
            lines.append(state.rawValue + ": " + (names + (more > 0 ? ["… \(more) more"] : [])).joined(separator: ", "))
        }
        return SupervisorText.bounded(lines.joined(separator: "\n"), maxBytes: maxPullBytes)
    }

    private static func words(_ decision: ReviewDecision) -> String {
        switch decision {
        case .approved: "approved"
        case .changesRequested: "changes requested"
        case .reviewRequired: "review required"
        case .none: "none"
        }
    }

    private static func words(_ mergeable: Mergeability) -> String {
        switch mergeable {
        case .mergeable: "mergeable"
        case .conflicting: "conflicting"
        case .unknown: "mergeability unknown"
        }
    }
}
