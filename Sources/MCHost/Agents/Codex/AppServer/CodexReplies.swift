import Foundation
import MCProtocol

/// Reads app-server's answers to Octopod's command requests into what a client is shown.
///
/// Every answer is untrusted. Each reader is tolerant and bounded: an entry of the wrong
/// kind is skipped, lists are capped, text is cleaned (`CodexShown`) and cut, and a value
/// that names something (a path, a URL, an id) is used only when it can be used exactly as
/// it came. An answer without the list or object it must hold is not an empty one: its
/// reader returns nil, and the command refuses (`CodexSession.readable`). Nothing here traps.
///
/// The shapes are those of the 0.172.0 schema. No recording of a live answer backs them: a
/// member Codex names differently reads as absent.
enum CodexReplies {
    static let maxRows = 512
    static let maxMatches = 64
    static let maxShortLength = 64
    static let maxURLBytes = 2_048
    static let maxGoalBytes = 4 << 10
    static let maxQueryBytes = 256
    static let secureScheme = "https"
    static let directoryMatch = "directory"
    static let fileMatch = "file"

    // MARK: File search

    /// `fuzzyFileSearch`: paths under `cwd`, best match first, each once. Left out: a match
    /// under another root, one that is neither a file nor a directory, an absolute path, one
    /// with an empty, `.` or `..` part, one with a hidden character, and one that is too long.
    /// Nil when the answer holds no list.
    static func files(_ reply: JSONValue, cwd: String) -> [FileMatch]? {
        guard let listed = WireField.array(reply, "files") else { return nil }
        var seen: Set<String> = []
        let matches = listed.compactMap { match -> FileMatch? in
            guard WireField.string(match, "root") == cwd, let path = WireField.string(match, "path"), isRelativePath(path),
                  let kind = WireField.string(match, "match_type"), kind == directoryMatch || kind == fileMatch,
                  seen.insert(path).inserted
            else { return nil }
            return FileMatch(path: path, isDirectory: kind == directoryMatch)
        }
        return Array(matches.prefix(maxMatches))
    }

    /// A path that stays under the folder it is relative to, with nothing hidden in it. Its
    /// size is checked before it is scanned.
    static func isRelativePath(_ path: String) -> Bool {
        guard path.utf8.count <= CodexShown.pathLength, CodexShown.isClean(path, maxLength: CodexShown.pathLength),
              !path.hasPrefix("~")
        else { return false }
        return !path.split(separator: "/", omittingEmptySubsequences: false).contains { $0.isEmpty || $0 == "." || $0 == ".." }
    }

    /// The strings of a list that are clean absolute paths, each once.
    static func paths(_ listed: JSONValue?) -> [String] {
        guard case .array(let entries)? = listed else { return [] }
        var seen: Set<String> = []
        return entries.prefix(maxRows).compactMap { entry -> String? in
            guard case .string(let path) = entry, CodexCatalog.isAbsolutePath(path), seen.insert(path).inserted else { return nil }
            return path
        }
    }

    // MARK: Addresses and ids

    /// A URL the laptop may open in a browser: `https`, with a host and no user or password
    /// in it, nothing hidden, at most `maxURLBytes`. Returned exactly as it came, or not at all.
    static func url(_ text: String?) -> String? {
        guard let text, text.utf8.count <= maxURLBytes, CodexShown.isClean(text, maxLength: maxURLBytes),
              !text.contains(where: \.isWhitespace), let parts = URLComponents(string: text),
              parts.scheme?.lowercased() == secureScheme, !(parts.host ?? "").isEmpty, parts.user == nil, parts.password == nil
        else { return nil }
        return text
    }

    /// The thread a fork made: a UUID that is not the thread it was forked from.
    static func forked(_ reply: JSONValue, from thread: String) -> String? {
        guard let id = WireField.string(reply["thread"], "id"), CodexEventMapper.isThreadId(id),
              id.lowercased() != thread.lowercased()
        else { return nil }
        return id
    }

    // MARK: Tables

    /// The rate-limit windows as rows: which limit, how much of it is used, when it resets.
    static func usage(_ limits: AgentLimits) -> CommandOutput {
        let stamp = ISO8601DateFormatter()
        var rows = limits.windows.map { window -> [String] in
            let used = "\(Int(window.usedPercent.rounded()))% used"
            return [label(minutes: window.windowMinutes), window.resetsAt.map { "\(used), resets \(stamp.string(from: $0))" } ?? used]
        }
        if limits.rejected { rows.append(["Status", "A limit is used up"]) }
        return table("Usage", rows)
    }

    static func label(minutes: Int?) -> String {
        guard let minutes else { return "Limit" }
        let hours = minutes / 60
        if minutes % 1_440 == 0 { return "\(minutes / 1_440)-day limit" }
        return minutes % 60 == 0 ? "\(hours)-hour limit" : "\(minutes)-minute limit"
    }

    static let hookSources: Set = [
        "system", "user", "project", "mdm", "sessionFlags", "plugin", "cloudRequirements", "cloudManagedConfig",
        "legacyManagedConfigFile", "legacyManagedConfigMdm",
    ]
    static let hookTrust: Set = ["managed", "untrusted", "trusted", "modified"]
    static let hookHandlers: Set = ["command", "mcpTool", "prompt", "agent"]
    static let unknownWord = "unknown"

    /// `hooks/list`: event, matcher, what runs, where it is configured, whether Codex trusts
    /// it and whether it is on. The matcher and the command are shown with every hidden
    /// character made visible. An event, source, trust or handler Octopod does not know is
    /// shown as "unknown": a hook that runs is never left out. Nil when the answer holds no list.
    static func hooks(_ reply: JSONValue) -> CommandOutput? {
        guard let folders = WireField.array(reply, "data") else { return nil }
        let listed = folders.flatMap { WireField.array($0, "hooks") ?? [] }
        let rows = listed.prefix(maxRows).compactMap { hook -> [String]? in
            guard case .object = hook else { return nil }
            let event = word(hook, "eventName", among: CodexEventMapper.hookEvents)
            let handler = word(hook, "handlerType", among: hookHandlers)
            let runs = WireField.string(hook, "command") ?? [WireField.string(hook, "server"), WireField.string(hook, "tool")]
                .compactMap { $0 }.joined(separator: " ")
            return [
                event, revealed(WireField.string(hook, "matcher") ?? ""), runs.isEmpty ? handler : "\(handler): \(revealed(runs))",
                word(hook, "source", among: hookSources), word(hook, "trustStatus", among: hookTrust),
                WireField.bool(hook, "enabled") == false ? "off" : "on",
            ]
        }
        return table("Hooks", rows)
    }

    /// `thread/queue/list`: the entry's id and the first line of its text. Nil when the
    /// answer holds no list.
    static func queue(_ reply: JSONValue) -> CommandOutput? {
        guard let listed = WireField.array(reply, "data") else { return nil }
        let rows = listed.compactMap { entry -> [String]? in
            guard let id = WireField.id(entry, "id"), CodexEventMapper.isItemId(id) else { return nil }
            let text = (WireField.array(entry, "input") ?? []).lazy.compactMap { WireField.string($0, "text") }.first ?? ""
            return [id, CodexShown.line(text)]
        }
        return table("Queued messages", rows)
    }

    /// The instruction files Codex loaded (AGENTS.md), one row each.
    static func instructions(_ paths: [String]) -> CommandOutput {
        table("Instruction files", paths.map { [$0] })
    }

    /// `thread/backgroundTerminals/list`: the terminals still running, by process id, each
    /// once, at most `BackgroundTaskInfo.maxTasks`. Nil when the answer holds no list.
    static func background(_ reply: JSONValue) -> [BackgroundTaskInfo]? {
        guard let listed = WireField.array(reply, "data") else { return nil }
        var seen: Set<String> = []
        let tasks = listed.compactMap { terminal -> BackgroundTaskInfo? in
            guard let id = WireField.id(terminal, "processId"), CodexEventMapper.isItemId(id), seen.insert(id).inserted else { return nil }
            let command = CodexShown.line(CodexShown.command(CodexShown.head(WireField.string(terminal, "command") ?? "", maxBytes: CodexShown.detailBytes)))
            return BackgroundTaskInfo(id: id, kind: .shell, summary: command)
        }
        return Array(tasks.prefix(BackgroundTaskInfo.maxTasks))
    }

    static let goalStates: Set = ["active", "paused", "blocked", "usageLimited", "budgetLimited", "complete"]
    static let noGoal = "No goal is set."

    /// `thread/goal/get`: the objective and its state, or that there is none (`goal: null`).
    /// Nil when the answer has no `goal` member, or one that is neither null nor an object
    /// with a text objective.
    static func goal(_ reply: JSONValue) -> CommandOutput? {
        guard let goal = reply["goal"] else { return nil }
        if goal == .null { return .text(noGoal) }
        guard let text = WireField.string(goal, "objective") else { return nil }
        let objective = CodexShown.block(text, maxBytes: maxGoalBytes)
        guard CodexShown.nonBlank(objective) != nil else { return .text(noGoal) }
        return .text("\(objective)\n(\(word(goal, "status", among: goalStates)))")
    }

    /// The plan type of `account/read`, when it is a plain word.
    static func plan(_ reply: JSONValue) -> String? {
        WireField.string(reply["account"], "planType").flatMap { LaunchRecord.isSafeOption($0) ? $0 : nil }
    }

    // MARK: Reading

    static func table(_ title: String, _ rows: [[String]]) -> CommandOutput {
        .table(title: title, rows: Array(rows.prefix(maxRows)))
    }

    /// The member when it is one of the words Octopod knows, else "unknown".
    static func word(_ value: JSONValue?, _ key: String, among known: Set<String>) -> String {
        WireField.string(value, key).flatMap { known.contains($0) ? $0 : nil } ?? unknownWord
    }

    /// One line with every hidden character made visible, cut to the summary length.
    static func revealed(_ text: String) -> String {
        let first = CodexShown.head(text, maxBytes: CodexShown.detailBytes).split(maxSplits: 1, whereSeparator: \.isNewline).first ?? ""
        return TextSanitizer.reveal(String(first), maxLength: CodexShown.summaryLength).text
    }
}
