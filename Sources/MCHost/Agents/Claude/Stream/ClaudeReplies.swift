import Foundation
import MCProtocol

/// Reads the CLI's answers to Octopod's control requests into what a client is shown.
///
/// Every answer is untrusted. Each reader is tolerant and bounded: a member of the wrong
/// kind is skipped, lists are capped, text is sanitized (`TextSanitizer`) and cut, and a
/// number must be a whole, non-negative count that fits an `Int`. What cannot be read is
/// left out; nothing here fails.
///
/// The shapes are those of the CLI's own schema for these requests. No recording of a live
/// answer backs them: a member the CLI names differently reads as absent.
enum ClaudeReplies {
    static let maxRows = 512
    static let maxCellLength = 200
    static let maxShortLength = 64
    static let maxPathLength = 1_024
    static let maxMatches = 64
    static let maxOutputBytes = 16 << 10
    static let maxToolCount = 100_000
    static let directorySuffix = "/"

    // MARK: File search

    /// `file_suggestions`: paths under the session's folder, best match first, each once.
    /// A directory ends with a separator on the wire. Left out: an absolute path, one with an
    /// empty, `.` or `..` component, one with a hidden character, and one that is too long.
    /// When the answer says which folder its paths are relative to and that is not one of
    /// `folders`, nothing is returned.
    static func fileMatches(_ reply: JSONValue, folders: Set<String>) -> [FileMatch] {
        if let base = reply["cwd"], base != .null {
            guard let named = base.stringValue, folders.contains(named) else { return [] }
        }
        var seen: Set<String> = []
        let matches = ClaudeWireRead.list(reply["suggestions"]) { suggestion -> FileMatch? in
            guard let raw = suggestion["path"]?.stringValue else { return nil }
            let isDirectory = raw.hasSuffix(directorySuffix)
            let path = isDirectory ? String(raw.dropLast()) : raw
            guard isRelativePath(path), seen.insert(path).inserted else { return nil }
            return FileMatch(path: path, isDirectory: isDirectory)
        }
        return Array(matches.prefix(maxMatches))
    }

    /// A path of at most `maxPathLength` bytes that stays under the folder it is relative to,
    /// with nothing hidden in it. Its size is checked before it is scanned.
    static func isRelativePath(_ path: String) -> Bool {
        guard path.utf8.count <= maxPathLength, ClaudeEventMapper.isClean(path, maxLength: maxPathLength), !path.hasPrefix("~")
        else { return false }
        return !path.split(separator: "/", omittingEmptySubsequences: false).contains { $0.isEmpty || $0 == "." || $0 == ".." }
    }

    // MARK: MCP

    /// `mcp_status`: every server once, with how many tools a connected one offers.
    static func servers(_ reply: JSONValue) -> [McpServerInfo] {
        var seen: Set<String> = []
        let servers = ClaudeWireRead.list(reply["mcpServers"]) { server -> McpServerInfo? in
            let name = cell(server["name"], maxLength: ClaudeEventMapper.maxNameLength)
            guard !name.isEmpty, seen.insert(name).inserted else { return nil }
            let tools: Int? = if case .array(let listed) = server["tools"] { listed.count } else { count(server["toolCount"]) }
            return McpServerInfo(
                name: name, state: ClaudeEventMapper.serverState(server["status"]?.stringValue ?? ""),
                toolCount: tools.map { min($0, maxToolCount) })
        }
        return Array(servers.prefix(ClaudeEventMapper.maxServers))
    }

    // MARK: Rewind

    struct Rewind: Sendable, Equatable {
        let files: [String]
        let added: Int
        let removed: Int
    }

    /// `rewind_files`: nil unless the CLI says, in so many words, that it can rewind.
    static func rewind(_ reply: JSONValue) -> Rewind? {
        guard reply["canRewind"] == .bool(true) else { return nil }
        let files = ClaudeWireRead.list(reply["filesChanged"], max: maxRows) { file -> String? in
            let path = cell(file, maxLength: maxPathLength)
            return path.isEmpty ? nil : path
        }
        return Rewind(files: files, added: count(reply["insertions"]) ?? 0, removed: count(reply["deletions"]) ?? 0)
    }

    // MARK: Context

    /// `get_context_usage`: the share of the context window in use, 0...100. The CLI's own
    /// percentage when it is a number in that range, else used over the window's size.
    static func contextPercent(_ reply: JSONValue) -> Double? {
        if let said = ClaudeWireRead.number(reply["percentage"]), (0...100).contains(said) { return said }
        guard let used = count(reply["totalTokens"]), let window = count(reply["maxTokens"]), window > 0 else { return nil }
        return min(100, Double(used) / Double(window) * 100)
    }

    /// `get_context_usage` as a table: the total, then one row per category.
    static func context(_ reply: JSONValue) -> CommandOutput {
        var rows: [[String]] = []
        if let used = count(reply["totalTokens"]), let window = count(reply["maxTokens"]) {
            rows.append(["Total", "\(used) of \(window) tokens"])
        }
        rows += ClaudeWireRead.list(reply["categories"], max: maxRows) { category -> [String]? in
            let name = cell(category["name"])
            guard !name.isEmpty, let tokens = count(category["tokens"]) else { return nil }
            return [name, String(tokens)]
        }
        return table("Context", rows)
    }

    /// The memory files `get_context_usage` lists as loaded: path, kind, tokens.
    static func memoryFiles(_ reply: JSONValue) -> CommandOutput {
        let rows = ClaudeWireRead.list(reply["memoryFiles"], max: maxRows) { file -> [String]? in
            let path = cell(file["path"], maxLength: maxPathLength)
            guard !path.isEmpty else { return nil }
            return [path, cell(file["type"], maxLength: maxShortLength), count(file["tokens"]).map(String.init) ?? ""]
        }
        return table("Memory files", rows)
    }

    // MARK: Usage and status

    static let usageWindows: [(key: String, label: String)] = [("five_hour", "5-hour limit"), ("seven_day", "7-day limit")]
    static let maxCostUSD = ClaudeUsage.maxCostUSD

    /// `get_usage`: the session's totals and the subscription's windows. The cost is a
    /// list-price estimate; a subscription is not billed for it.
    static func usage(_ reply: JSONValue) -> CommandOutput {
        var rows: [[String]] = []
        let session = reply["session"]
        if let cost = ClaudeWireRead.number(session?["total_cost_usd"]), (0...maxCostUSD).contains(cost) {
            rows.append(["Cost (list price)", String(format: "$%.2f", cost)])
        }
        if let added = count(session?["total_lines_added"]), let removed = count(session?["total_lines_removed"]) {
            rows.append(["Lines", "+\(added) −\(removed)"])
        }
        let plan = cell(reply["subscription_type"], maxLength: maxShortLength)
        if !plan.isEmpty { rows.append(["Plan", plan]) }
        for window in usageWindows {
            let limit = reply["rate_limits"]?[window.key]
            guard let used = ClaudeWireRead.number(limit?["utilization"]), (0...100).contains(used) else { continue }
            let resets = cell(limit?["resets_at"], maxLength: maxShortLength)
            rows.append([window.label, "\(Int(used.rounded()))% used" + (resets.isEmpty ? "" : ", resets \(resets)")])
        }
        return table("Usage", rows)
    }

    /// `get_settings`: the model and effort the session runs with, and nothing else of the
    /// answer. Its `effective` and `sources` members hold the user's settings files, which
    /// may carry secrets (`env`): they are never read.
    static func status(_ reply: JSONValue) -> CommandOutput {
        let applied = reply["applied"]
        let rows = [("Model", applied?["model"]), ("Effort", applied?["effort"])].compactMap { label, value -> [String]? in
            let text = cell(value, maxLength: maxShortLength)
            return text.isEmpty ? nil : [label, text]
        }
        return table("Status", rows)
    }

    // MARK: Rules, hooks and task output

    static let notInEffect = "not in effect"

    /// `list_permission_rules`: behaviour, the rule as stored with every hidden character
    /// made visible, where it comes from, and whether the session ignores it.
    static func rules(_ reply: JSONValue) -> CommandOutput {
        let rows = ClaudeWireRead.list(reply["rules"], max: maxRows) { rule -> [String]? in
            guard let stored = rule["rule"]?.stringValue, !stored.isEmpty else { return nil }
            return [
                cell(rule["behavior"], maxLength: maxShortLength), revealed(stored), cell(rule["source"], maxLength: maxShortLength),
                rule["notInEffect"] == .bool(true) ? notInEffect : "",
            ]
        }
        return table("Permission rules", rows)
    }

    /// `get_hooks_listing`: event, matcher, kind, what runs, and where it is configured.
    static func hooks(_ reply: JSONValue) -> CommandOutput {
        let rows = ClaudeWireRead.list(reply["hooks"], max: maxRows) { hook -> [String]? in
            let event = cell(hook["event"], maxLength: maxShortLength)
            guard !event.isEmpty else { return nil }
            return [
                event, revealed(hook["matcher"]?.stringValue ?? ""), cell(hook["type"], maxLength: maxShortLength),
                revealed(hook["displayText"]?.stringValue ?? ""), cell(hook["sourceLabel"], maxLength: maxShortLength),
            ]
        }
        return table("Hooks", rows)
    }

    /// `get_task_output`: the end of what a background task printed, as plain text.
    static func taskOutput(_ reply: JSONValue) -> CommandOutput {
        let printed = reply["output"]?.stringValue ?? ""
        return .text(TextSanitizer.multiline(String(printed.suffix(maxOutputBytes)), maxBytes: maxOutputBytes))
    }

    // MARK: Reading

    static func table(_ title: String, _ rows: [[String]]) -> CommandOutput {
        .table(title: title, rows: Array(rows.prefix(maxRows)))
    }

    /// A string as one clean line of at most `maxLength` characters; empty for anything else.
    static func cell(_ value: JSONValue?, maxLength: Int = maxCellLength) -> String {
        guard let text = value?.stringValue else { return "" }
        return TextSanitizer.plain(String(text.prefix(4 * maxLength)), maxLength: maxLength)
    }

    /// Text shown with nothing hidden: a control or invisible character becomes a visible token.
    static func revealed(_ text: String) -> String {
        TextSanitizer.reveal(String(text.prefix(4 * maxCellLength)), maxLength: maxCellLength).text
    }

    /// A whole number of zero or more that fits an `Int`.
    static func count(_ value: JSONValue?) -> Int? {
        ClaudeWireRead.integer(value).flatMap { $0 >= 0 ? $0 : nil }
    }
}
