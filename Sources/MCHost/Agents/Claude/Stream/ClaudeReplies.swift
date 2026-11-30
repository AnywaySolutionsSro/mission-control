import Foundation
import MCProtocol

/// Reads the CLI's answers to Octopod's control requests into what a client is shown.
///
/// Every answer is untrusted. Each reader is tolerant and bounded: a member of the wrong
/// kind is skipped, lists are capped, text is sanitized (`TextSanitizer`) and cut, and a
/// number must be a whole, non-negative count that fits an `Int`. An entry that cannot be
/// read is left out. An answer whose main member is missing or of the wrong kind is `nil`:
/// "unreadable" is never shown as "none".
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
    /// `folders`, there are no matches.
    /// Nil when the answer has no list of suggestions.
    static func fileMatches(_ reply: JSONValue, folders: Set<String>) -> [FileMatch]? {
        guard case .array = reply["suggestions"] else { return nil }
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

    /// `mcp_status`: every server once, with how many tools a connected one offers. A server
    /// whose name would have to be cleaned is left out: the name is what a reconnect sends.
    /// Nil when the answer has no list of servers.
    static func servers(_ reply: JSONValue) -> [McpServerInfo]? {
        guard case .array = reply["mcpServers"] else { return nil }
        var seen: Set<String> = []
        let servers = ClaudeWireRead.list(reply["mcpServers"]) { server -> McpServerInfo? in
            guard let name = ClaudeWireRead.short(server["name"]), ClaudeEventMapper.isClean(name, maxLength: ClaudeEventMapper.maxNameLength),
                  seen.insert(name).inserted
            else { return nil }
            let tools: Int? = if case .array(let listed) = server["tools"] { listed.count } else { count(server["toolCount"]) }
            return McpServerInfo(
                name: name, state: ClaudeEventMapper.serverState(server["status"]?.stringValue ?? ""),
                toolCount: tools.map { min($0, maxToolCount) })
        }
        return Array(servers.prefix(ClaudeEventMapper.maxServers))
    }

    /// What `mcp_authenticate` answered.
    enum SignIn: Sendable, Equatable {
        /// The page to open: a plain `https` address, and the Studio's localhost port the CLI
        /// waits on for its callback (nil when it expects none, as for a claude.ai connector).
        case page(String, callbackPort: Int?)
        /// The server needs no sign-in (`requiresUserAction: false`).
        case signedIn
    }

    static let maxPageBytes = 2_048
    private static let hostScalars = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-".unicodeScalars)

    /// `mcp_authenticate`: `{authUrl, requiresUserAction, callbackExpected, callbackPort, …}`.
    /// A page is handed on only as an `https` address of printable ASCII within
    /// `maxPageBytes`, with a plain host and no user or password. When the CLI expects a
    /// callback, its `callbackPort` must be a port and the page's loopback `redirect_uri`
    /// must name exactly that port: a page that sends the browser elsewhere on the Studio is
    /// refused. A page with a loopback `redirect_uri` while the CLI expects no callback is
    /// refused too. Nil for anything else: an answer that does not say, or a page Octopod
    /// would not open.
    static func signIn(_ reply: JSONValue) -> SignIn? {
        guard case .bool(let needed) = reply["requiresUserAction"] else { return nil }
        guard needed else { return .signedIn }
        guard let raw = reply["authUrl"]?.stringValue, isPage(raw) else { return nil }
        let redirect = SignInLinks.callback(of: raw)?.port
        guard case .bool(true) = reply["callbackExpected"] else { return redirect == nil ? .page(raw, callbackPort: nil) : nil }
        guard let port = count(reply["callbackPort"]), SessionPort.isValid(port: port), redirect == port else { return nil }
        return .page(raw, callbackPort: port)
    }

    static func isPage(_ raw: String) -> Bool {
        guard raw.utf8.count <= maxPageBytes, raw.unicodeScalars.allSatisfy({ $0.value > 0x20 && $0.value < 0x7F && $0 != "\\" }),
              let parts = URLComponents(string: raw), parts.scheme?.lowercased() == "https", parts.user == nil, parts.password == nil,
              let host = parts.host, !host.isEmpty, host.unicodeScalars.allSatisfy(hostScalars.contains)
        else { return false }
        return true
    }

    // MARK: Rewind

    /// What the CLI said about a rewind.
    enum Rewind: Sendable, Equatable {
        /// `canRewind: true`. `files` is nil when the answer has no list of changed files.
        case possible(files: [String]?, added: Int, removed: Int)
        /// `canRewind: false`.
        case refused
        /// Neither: the answer does not say.
        case unsaid
    }

    /// `rewind_files`: possible only when the CLI says so in so many words.
    static func rewind(_ reply: JSONValue) -> Rewind {
        guard case .bool(let can) = reply["canRewind"] else { return .unsaid }
        guard can else { return .refused }
        var files: [String]?
        if case .array = reply["filesChanged"] {
            files = ClaudeWireRead.list(reply["filesChanged"], max: maxRows) { file -> String? in
                let path = cell(file, maxLength: maxPathLength)
                return path.isEmpty ? nil : path
            }
        }
        return .possible(files: files, added: count(reply["insertions"]) ?? 0, removed: count(reply["deletions"]) ?? 0)
    }

    // MARK: Context

    /// `get_context_usage`: the share of the context window in use, 0...100. The CLI's own
    /// percentage when it is a number in that range, else used over the window's size.
    static func contextPercent(_ reply: JSONValue) -> Double? {
        if let said = ClaudeWireRead.number(reply["percentage"]), (0...100).contains(said) { return said }
        guard let used = count(reply["totalTokens"]), let window = count(reply["maxTokens"]), window > 0 else { return nil }
        return min(100, Double(used) / Double(window) * 100)
    }

    /// `get_context_usage` as a table: the total, then one row per category. Nil when the
    /// answer has no list of categories.
    static func context(_ reply: JSONValue) -> CommandOutput? {
        guard case .array = reply["categories"] else { return nil }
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

    /// The memory files `get_context_usage` lists as loaded: path, kind, tokens. Nil when the
    /// answer has no such list.
    static func memoryFiles(_ reply: JSONValue) -> CommandOutput? {
        guard case .array = reply["memoryFiles"] else { return nil }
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
    /// list-price estimate; a subscription is not billed for it. Nil when the answer has no
    /// `session` object.
    static func usage(_ reply: JSONValue) -> CommandOutput? {
        guard let session = reply["session"], case .object = session else { return nil }
        var rows: [[String]] = []
        if let cost = ClaudeWireRead.number(session["total_cost_usd"]), (0...maxCostUSD).contains(cost) {
            rows.append(["Cost (list price)", String(format: "$%.2f", cost)])
        }
        if let added = count(session["total_lines_added"]), let removed = count(session["total_lines_removed"]) {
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
    /// may carry secrets (`env`): they are never read. Nil when the answer has no `applied`
    /// object.
    static func status(_ reply: JSONValue) -> CommandOutput? {
        guard let applied = reply["applied"], case .object = applied else { return nil }
        let rows = [("Model", applied["model"]), ("Effort", applied["effort"])].compactMap { label, value -> [String]? in
            let text = cell(value, maxLength: maxShortLength)
            return text.isEmpty ? nil : [label, text]
        }
        return table("Status", rows)
    }

    // MARK: Rules, hooks and task output

    static let notInEffect = "not in effect"

    /// `list_permission_rules`: behaviour, the rule as stored with every hidden character
    /// made visible, where it comes from, and whether the session ignores it. A rule longer
    /// than a cell is cut and ends with `…`. Nil when the answer has no list of rules.
    static func rules(_ reply: JSONValue) -> CommandOutput? {
        guard case .array = reply["rules"] else { return nil }
        let rows = ClaudeWireRead.list(reply["rules"], max: maxRows) { rule -> [String]? in
            guard let stored = rule["rule"]?.stringValue, !stored.isEmpty else { return nil }
            return [
                cell(rule["behavior"], maxLength: maxShortLength), revealed(stored), cell(rule["source"], maxLength: maxShortLength),
                rule["notInEffect"] == .bool(true) ? notInEffect : "",
            ]
        }
        return table("Permission rules", rows)
    }

    /// `get_hooks_listing`: event, matcher, kind, the row's label as the CLI's own `/hooks`
    /// menu shows it, and where it is configured. Nothing more of a hook is read: not its
    /// stored command (`commandText`), not its raw entry (`editable`). A label longer than a
    /// cell is cut and ends with `…`. Nil when the answer has no list of hooks.
    static func hooks(_ reply: JSONValue) -> CommandOutput? {
        guard case .array = reply["hooks"] else { return nil }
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

    /// `get_task_output`: the end of what a background task printed, as plain text. Nil when
    /// the answer has no output text.
    static func taskOutput(_ reply: JSONValue) -> CommandOutput? {
        guard let printed = reply["output"]?.stringValue else { return nil }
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
