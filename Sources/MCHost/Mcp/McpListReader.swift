import Foundation
import MCProtocol

/// One server as an agent's CLI described it, values included. It stays on the host: what a
/// client gets is `entry`, which has the names of the variables and headers only.
struct McpServerDetails: Sendable, Equatable {
    var name: String
    var scope: McpScope = .unknown
    var transport: McpTransport = .unknown
    var state: McpServerInfo.State = .unknown
    var issue: String?
    var command: String?
    var args: [String] = []
    var url: String?
    var env: [(name: String, value: String)] = []
    var headers: [(name: String, value: String)] = []

    var entry: McpServerEntry {
        McpServerEntry(
            name: name, scope: scope, transport: transport, command: command, args: args, url: url, envNames: env.map(\.name),
            headerNames: headers.map(\.name), state: state, issue: issue)
    }

    /// The value of variable (or, `header`, header) `name`, as configured.
    func value(of name: String, header: Bool) -> String? {
        (header ? headers : env).first { header ? $0.name.lowercased() == name.lowercased() : $0.name == name }?.value
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.entry == rhs.entry && lhs.env.map { $0.name + "=" + $0.value } == rhs.env.map { $0.name + "=" + $0.value }
            && lhs.headers.map { $0.name + ":" + $0.value } == rhs.headers.map { $0.name + ":" + $0.value }
    }
}

/// Reads what `claude mcp list|get` and `codex mcp list|get --json` print. The output is
/// untrusted: it is cut to `maxOutputBytes` before it is read, every list is capped, every
/// string shown is cleaned (`TextSanitizer`) and cut, and a line or member that does not have
/// the expected shape is skipped. A server whose name the CLI would not take back is listed
/// as `.unknown` scope, so nothing is ever run with it.
enum McpListReader {
    static let maxOutputBytes = 256 << 10
    static let maxServers = 128
    static let maxShown = 512
    static let maxIssue = 300

    // MARK: Claude

    /// `claude mcp list`: `name: <command or url> - <status>`, one server per line.
    static func claudeList(_ output: Data) -> [McpServerDetails] {
        var seen: Set<String> = []
        var servers: [McpServerDetails] = []
        for line in lines(output) where servers.count < maxServers {
            // The name ends before the status starts; a line where it does not names nothing.
            guard let colon = line.range(of: ": "), let status = statusSplit(line), colon.upperBound <= status.lowerBound else { continue }
            let name = String(line[..<colon.lowerBound])
            guard let kept = keptName(name, agent: .claude), seen.insert(kept.name).inserted else { continue }
            var server = McpServerDetails(name: kept.name)
            (server.state, server.issue) = claudeState(String(line[status.upperBound...]))
            // A server awaiting approval is in the project's `.mcp.json`: `get` does not show it.
            if server.state == .pending, kept.editable { server.scope = .project }
            server.transport = claudeTransport(listed: String(line[colon.upperBound..<status.lowerBound]))
            servers.append(server)
        }
        return servers
    }

    /// The last ` - <status>` of a line: where a known status glyph starts.
    static func statusSplit(_ line: String) -> Range<String.Index>? {
        let marks = ["✓", "✘", "!", "⏸", "⊘", "-"].map { " - " + $0 + " " }
        return marks.compactMap { line.range(of: $0, options: .backwards) }.max { $0.lowerBound < $1.lowerBound }
            .map { $0.lowerBound..<line.index($0.lowerBound, offsetBy: 3) }
    }

    /// What a status says, and its issue (after ` — `).
    static func claudeState(_ status: String) -> (McpServerInfo.State, String?) {
        let parts = status.components(separatedBy: " — ")
        let head = parts[0]
        let issue = parts.count > 1 ? shown(parts.dropFirst().joined(separator: " — "), max: maxIssue) : nil
        let state: McpServerInfo.State = switch true {
        case head.hasPrefix("✓"): .connected
        case head.hasPrefix("! Needs authentication"): .needsAuth
        case head.hasPrefix("⏸"): .pending
        case head.hasPrefix("⊘"): .disabled
        case head.hasPrefix("✘"), head.hasPrefix("!"), head.hasPrefix("- "): .failed
        default: .unknown
        }
        return (state, issue)
    }

    /// `… (HTTP)` / `… (SSE)` is a remote server; anything else is a program.
    static func claudeTransport(listed: String) -> McpTransport {
        if listed.hasSuffix(" (HTTP)") { return .http }
        if listed.hasSuffix(" (SSE)") { return .sse }
        return .stdio
    }

    /// `claude mcp get <name>`: the server's scope, state, kind, program or address, and its
    /// variables and headers with their values. Nil when the output is not about `name`.
    static func claudeGet(_ output: Data, name: String) -> McpServerDetails? {
        let all = lines(output)
        guard all.first == name + ":" else { return nil }
        var server = McpServerDetails(name: name)
        var section: String?
        for line in all.dropFirst() {
            if line.hasPrefix("    "), let section {
                claudeSetting(String(line.dropFirst(4)), section: section, into: &server)
                continue
            }
            guard line.hasPrefix("  ") else { section = nil; continue }
            let field = line.dropFirst(2)
            section = field.hasSuffix(":") ? String(field.dropLast()) : nil
            claudeField(String(field), into: &server)
        }
        return server
    }

    private static func claudeField(_ field: String, into server: inout McpServerDetails) {
        guard let colon = field.range(of: ": ") else { return }
        let key = field[..<colon.lowerBound]
        let value = String(field[colon.upperBound...])
        switch key {
        case "Scope": server.scope = claudeScope(value)
        case "Status": server.state = claudeState(value).0
        case "Issue": server.issue = shown(value, max: maxIssue)
        case "Type": server.transport = McpTransport(rawValue: value) ?? .unknown
        case "Command": server.command = shown(value, max: maxShown)
        case "Args": server.args = value.split(separator: " ").prefix(McpValidation.maxArgs).map { shown(String($0), max: maxShown) }
        case "URL": server.url = shown(value, max: McpValidation.maxURLBytes)
        default: break
        }
    }

    /// `    NAME=value` under `Environment:`, `    Name: value` under `Headers:`. A name the
    /// CLI could not take back is skipped.
    private static func claudeSetting(_ text: String, section: String, into server: inout McpServerDetails) {
        switch section {
        case "Environment":
            guard let equals = text.firstIndex(of: "="), server.env.count < McpValidation.maxSettings else { return }
            let name = String(text[..<equals])
            guard McpValidation.isEnvName(name) else { return }
            server.env.append((name, String(text[text.index(after: equals)...])))
        case "Headers":
            guard let colon = text.range(of: ": "), server.headers.count < McpValidation.maxSettings else { return }
            let name = String(text[..<colon.lowerBound])
            guard McpValidation.isHeaderName(name) else { return }
            server.headers.append((name, String(text[colon.upperBound...])))
        default:
            return
        }
    }

    /// The scope's words in `claude mcp get` ("Local config (private to you in this project)").
    static func claudeScope(_ words: String) -> McpScope {
        if words.hasPrefix("Local config") { return .local }
        if words.hasPrefix("Project config") { return .project }
        if words.hasPrefix("User config") { return .user }
        return .unknown
    }

    // MARK: Codex

    /// `codex mcp list --json`: an array of servers. Nil when the output is not one. Codex
    /// does not connect to list: a server's state is `needsAuth` when it says it is not
    /// signed in, `disabled` when it is off, and otherwise unknown until a session reports it.
    static func codexList(_ output: Data) -> [McpServerDetails]? {
        guard output.count <= maxOutputBytes, case .array(let items)? = try? JSONDecoder().decode(JSONValue.self, from: output)
        else { return nil }
        var seen: Set<String> = []
        return items.prefix(maxServers * 2).compactMap { item -> McpServerDetails? in
            guard var server = codexServer(item), seen.insert(server.name).inserted else { return nil }
            if case .bool(false) = item["enabled"] {
                server.state = .disabled
            } else if item["auth_status"]?.stringValue == "not_logged_in" {
                server.state = .needsAuth
            }
            return server
        }.prefix(maxServers).map { $0 }
    }

    /// `codex mcp get <name> --json`: the server, values included. Nil when it is not `name`.
    static func codexGet(_ output: Data, name: String) -> McpServerDetails? {
        guard output.count <= maxOutputBytes, let item = try? JSONDecoder().decode(JSONValue.self, from: output),
              let server = codexServer(item), server.name == name
        else { return nil }
        return server
    }

    private static func codexServer(_ item: JSONValue) -> McpServerDetails? {
        guard let raw = item["name"]?.stringValue, let kept = keptName(raw, agent: .codex), let transport = item["transport"] else {
            return nil
        }
        var server = McpServerDetails(name: kept.name)
        server.scope = kept.editable ? .user : .unknown
        switch transport["type"]?.stringValue {
        case "stdio":
            server.transport = .stdio
            server.command = transport["command"]?.stringValue.map { shown($0, max: maxShown) }
            if case .array(let args)? = transport["args"] {
                server.args = args.prefix(McpValidation.maxArgs).compactMap { $0.stringValue.map { shown($0, max: maxShown) } }
            }
            server.env = pairs(transport["env"]).filter { McpValidation.isEnvName($0.name) }
        case "streamable_http":
            server.transport = .http
            server.url = transport["url"]?.stringValue.map { shown($0, max: McpValidation.maxURLBytes) }
            server.headers = pairs(transport["http_headers"]).filter { McpValidation.isHeaderName($0.name) }
        default:
            server.transport = .unknown
        }
        return server
    }

    /// The string members of an object, sorted by name, capped.
    private static func pairs(_ value: JSONValue?) -> [(name: String, value: String)] {
        guard case .object(let members)? = value else { return [] }
        return members.sorted { $0.key < $1.key }.prefix(McpValidation.maxSettings).compactMap { key, value in
            value.stringValue.map { (key, $0) }
        }
    }

    // MARK: Text

    /// The output's lines, cut to `maxOutputBytes` first. A line ending in `\r` loses it.
    static func lines(_ output: Data) -> [String] {
        String(decoding: output.prefix(maxOutputBytes), as: UTF8.self)
            .split(separator: "\n", omittingEmptySubsequences: false)
            .prefix(maxServers * 64)
            .map { $0.hasSuffix("\r") ? String($0.dropLast()) : String($0) }
    }

    /// A name as listed: kept exactly when the CLI of `agent` would take it back (`editable`),
    /// otherwise cleaned for display. Nil when nothing showable is left.
    static func keptName(_ raw: String, agent: AgentKind) -> (name: String, editable: Bool)? {
        if McpValidation.isServerName(raw, agent: agent) { return (raw, true) }
        let cleaned = shown(raw, max: McpValidation.maxNameBytes)
        return cleaned.isEmpty ? nil : (cleaned, false)
    }

    static func shown(_ text: String, max: Int) -> String {
        // The output is already capped; the prefix keeps a long line's cleaning short.
        TextSanitizer.plain(String(text.prefix(max * 2)), maxLength: max)
    }
}
