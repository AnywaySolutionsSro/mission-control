import Foundation
import MCProtocol

/// One server as an agent's CLI described it, values included. It stays on the host: what a
/// client gets is `entry`, which has the names of the variables and headers only.
struct McpServerDetails: Sendable {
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
    /// The arguments came from text that joins them with spaces (`claude mcp get`).
    var argsFromText = false
    /// The program, an argument or the address was cut or cleaned: not the server as it is.
    var isCut = false
    var bearerTokenEnvVar: String?

    /// What a client gets: names only, and the issue with every value of the server masked.
    var entry: McpServerEntry {
        McpServerEntry(
            name: name, scope: scope, transport: transport, command: command, args: args, url: url, envNames: env.map(\.name),
            headerNames: headers.map(\.name), state: state, issue: issue.map { McpMask.apply($0, hiding: secrets) },
            argsFromText: argsFromText, isCut: isCut, bearerTokenEnvVar: bearerTokenEnvVar)
    }

    /// Every value of its variables and headers.
    var secrets: [String] { (env + headers).map(\.value) }

    /// `text` as shown, noting when showing it changed it.
    mutating func keep(_ text: String, max: Int) -> String {
        let shown = McpListReader.shown(text, max: max)
        if shown != text { isCut = true }
        return shown
    }

    /// The value of variable (or, `header`, header) `name`, as configured.
    func value(of name: String, header: Bool) -> String? {
        (header ? headers : env).first { header ? $0.name.lowercased() == name.lowercased() : $0.name == name }?.value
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
    /// variables and headers with their values. Nil when the output is not about `name`, or
    /// says a field, a section or a setting twice: such output is not read at all. The fields
    /// come first; one after the first section (`OAuth`, `Timeout`) is not read.
    static func claudeGet(_ output: Data, name: String) -> McpServerDetails? {
        let all = lines(output)
        guard all.first == name + ":" else { return nil }
        var server = McpServerDetails(name: name)
        var seen: Set<String> = []
        var section: String?
        var inSections = false
        for line in all.dropFirst() {
            if line.hasPrefix("    ") {
                if let section, !claudeSetting(String(line.dropFirst(4)), section: section, into: &server) { return nil }
                continue
            }
            section = nil
            guard line.hasPrefix("  ") else { continue }
            let field = String(line.dropFirst(2))
            let key = field.hasSuffix(":") ? String(field.dropLast()) : field.components(separatedBy: ": ")[0]
            guard seen.insert(key).inserted else { return nil }
            if field.hasSuffix(":") {
                section = key
                inSections = true
            } else if !inSections {
                claudeField(field, into: &server)
            }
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
        case "Command": server.command = server.keep(value, max: maxShown)
        case "Args":
            // Joined with spaces by the CLI: an argument with a space reads as two.
            let words = value.isEmpty ? [] : value.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
            if words.count > McpValidation.maxArgs { server.isCut = true }
            server.args = words.prefix(McpValidation.maxArgs).map { server.keep($0, max: maxShown) }
            server.argsFromText = true
        case "URL": server.url = server.keep(value, max: McpValidation.maxURLBytes)
        default: break
        }
    }

    /// `    NAME=value` under `Environment:`, `    Name: value` under `Headers:`. A name the
    /// CLI could not take back is skipped; one said twice makes the output unreadable (false).
    private static func claudeSetting(_ text: String, section: String, into server: inout McpServerDetails) -> Bool {
        let pair: (name: String, value: String)
        switch section {
        case "Environment":
            guard let equals = text.firstIndex(of: "=") else { return true }
            pair = (String(text[..<equals]), String(text[text.index(after: equals)...]))
            guard McpValidation.isEnvName(pair.name) else { return true }
            guard !server.env.contains(where: { $0.name == pair.name }) else { return false }
            if server.env.count < McpValidation.maxSettings { server.env.append(pair) }
        case "Headers":
            guard let colon = text.range(of: ": ") else { return true }
            pair = (String(text[..<colon.lowerBound]), String(text[colon.upperBound...]))
            guard McpValidation.isHeaderName(pair.name) else { return true }
            guard !server.headers.contains(where: { $0.name.lowercased() == pair.name.lowercased() }) else { return false }
            if server.headers.count < McpValidation.maxSettings { server.headers.append(pair) }
        default:
            return true
        }
        return true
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
            server.command = transport["command"]?.stringValue.map { server.keep($0, max: maxShown) }
            if case .array(let args)? = transport["args"] {
                if args.count > McpValidation.maxArgs { server.isCut = true }
                server.args = args.prefix(McpValidation.maxArgs).compactMap { $0.stringValue.map { server.keep($0, max: maxShown) } }
            }
            server.env = pairs(transport["env"]).filter { McpValidation.isEnvName($0.name) }
        case "streamable_http":
            server.transport = .http
            server.url = transport["url"]?.stringValue.map { server.keep($0, max: McpValidation.maxURLBytes) }
            server.headers = pairs(transport["http_headers"]).filter { McpValidation.isHeaderName($0.name) }
            server.bearerTokenEnvVar = transport["bearer_token_env_var"]?.stringValue.flatMap { McpValidation.isEnvName($0) ? $0 : nil }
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

    /// The output's lines, cut to `maxOutputBytes` first. `\n`, `\r\n` and `\r` all end a
    /// line (`\r\n` is one `Character` in Swift, so splitting on `\n` alone would miss it).
    static func lines(_ output: Data) -> [String] {
        String(decoding: output.prefix(maxOutputBytes), as: UTF8.self)
            .split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .prefix(maxServers * 64)
            .map(String.init)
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

/// Masks a server's secret values in text the user is shown or the host logs.
enum McpMask {
    /// Values of one or two characters are left: masking them would mask ordinary text.
    static let minimumLength = 3

    /// `text` with every value in `secrets`, and its JSON-escaped form, as `•••`. The longest
    /// value goes first, so a value that holds a shorter one is masked whole.
    static func apply(_ text: String, hiding secrets: [String]) -> String {
        let forms = Set(secrets.filter { $0.count >= minimumLength }.flatMap { [$0, escaped($0)] })
        return forms.sorted { $0.count > $1.count }.reduce(text) { $0.replacingOccurrences(of: $1, with: McpCommandText.mask) }
    }

    /// `value` as it reads inside a JSON string.
    static func escaped(_ value: String) -> String {
        String(ClaudeJSONWriter.text(.string(value)).dropFirst().dropLast())
    }
}
