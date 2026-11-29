import Foundation
import MCProtocol

/// One configured MCP server, reduced to what may be shown: no value of an environment
/// variable, a header or an argument, and of a URL only its host.
struct McpServer: Equatable, Sendable {
    let name: String
    /// `project-mcp`, `claude-user`, `claude-local` or `codex-config`.
    let source: String
    /// `stdio`, `http`, `sse` or `ws`; "?" when the config says something else or nothing.
    let transport: String
    /// The command's file name or the URL's host; "?" when there is neither.
    let target: String
    let environment: [String]
    let headers: [String]
}

/// What the doctor takes from `~/.claude.json`. The file holds the account and its
/// credentials, so it is never shown, outlined or searched: only this is extracted.
struct ClaudeUserFile: Equatable, Sendable {
    /// The user's MCP servers.
    let servers: [McpServer]
    /// The attached project's own MCP servers.
    let projectServers: [McpServer]
    /// Whether the attached project's folder is trusted; nil when the file does not say.
    let trusted: Bool?
}

/// The MCP servers both agents and the project are configured with (spec §15.2).
enum McpCatalog {
    static let maxServers = 60
    static let maxLineBytes = 400
    static let maxNameBytes = 80
    static let maxListedNames = 16
    /// `~/.claude.json` grows with use; one larger than this is not read.
    static let maxClaudeUserBytes = 8 << 20
    static let transports: Set<String> = ["stdio", "http", "sse", "ws"]

    /// One line per server: `name · source · transport · command name or URL host`, then
    /// the names of its environment variables and headers. At most `maxServers`, with a
    /// last line counting the rest.
    static func servers(roots: AgentConfigRoots) -> [String] {
        let all = all(roots: roots)
        let lines = all.prefix(maxServers).map(line)
        return all.count > maxServers ? lines + ["… \(all.count - maxServers) more servers not shown"] : lines
    }

    /// How many servers are configured, listed or not.
    static func count(roots: AgentConfigRoots) -> Int {
        all(roots: roots).count
    }

    /// The project's `.mcp.json`, then `~/.claude.json` (the user's and the project's own),
    /// then `~/.codex/config.toml`; by name within each.
    static func all(roots: AgentConfigRoots) -> [McpServer] {
        var found: [McpServer] = []
        if case .success(let data) = roots.read(.projectMcp), let json = try? JSONDecoder().decode(JSONValue.self, from: data) {
            found += servers(in: json["mcpServers"], source: ConfigTarget.projectMcp.rawValue)
        }
        if let file = claudeUserFile(roots: roots) { found += file.servers + file.projectServers }
        if case .success(let data) = roots.read(.codexConfig), let text = String(data: data, encoding: .utf8) {
            found += codexServers(in: TomlScanner.scan(text))
        }
        return found
    }

    static func claudeUserFile(roots: AgentConfigRoots) -> ClaudeUserFile? {
        guard case .success(let data) = roots.read(roots.home + "/.claude.json", maxBytes: maxClaudeUserBytes),
              let json = try? JSONDecoder().decode(JSONValue.self, from: data)
        else { return nil }
        let project = roots.project.flatMap { json["projects"]?[$0] }
        var trusted: Bool?
        if case .bool(let flag)? = project?["hasTrustDialogAccepted"] { trusted = flag }
        return ClaudeUserFile(
            servers: servers(in: json["mcpServers"], source: "claude-user"),
            projectServers: servers(in: project?["mcpServers"], source: "claude-local"), trusted: trusted)
    }

    /// Whether Codex's config trusts the attached project's folder; nil when it does not say.
    static func codexTrusts(roots: AgentConfigRoots) -> Bool? {
        guard let project = roots.project, case .success(let data) = roots.read(.codexConfig), let text = String(data: data, encoding: .utf8),
              let level = TomlScanner.scan(text).strings(under: ["projects", project])[["trust_level"]]
        else { return nil }
        return level == "trusted"
    }

    // MARK: - JSON

    private static func servers(in value: JSONValue?, source: String) -> [McpServer] {
        guard case .object(let members)? = value else { return [] }
        return members.sorted { $0.key < $1.key }.compactMap { name, definition in
            guard case .object(let fields) = definition else { return nil }
            return McpServer(
                name: name, source: source, transport: transport(fields["type"]?.stringValue, hasCommand: fields["command"] != nil, hasURL: fields["url"] != nil),
                target: target(command: fields["command"]?.stringValue, url: fields["url"]?.stringValue),
                environment: names(fields["env"]), headers: names(fields["headers"]))
        }
    }

    private static func names(_ value: JSONValue?) -> [String] {
        guard case .object(let members)? = value else { return [] }
        return members.keys.sorted()
    }

    private static func transport(_ type: String?, hasCommand: Bool, hasURL: Bool) -> String {
        if let type { return transports.contains(type) ? type : "?" }
        if hasCommand { return "stdio" }
        return hasURL ? "http" : "?"
    }

    private static func target(command: String?, url: String?) -> String {
        if let command { return (command as NSString).lastPathComponent }
        return url.flatMap { URLComponents(string: $0)?.host } ?? "?"
    }

    // MARK: - TOML

    /// `[mcp_servers.<name>]` tables: `command`, `url`, `type`, the keys of `env`,
    /// `http_headers` and `env_http_headers`, and the variable `bearer_token_env_var` names.
    private static func codexServers(in scan: TomlScan) -> [McpServer] {
        var names: Set<String> = []
        for item in scan.items {
            if case .table(let path, _) = item, path.count >= 2, path[0] == "mcp_servers" { names.insert(path[1]) }
        }
        return names.sorted().map { name in
            let strings = scan.strings(under: ["mcp_servers", name])
            let keys = scan.pairs.map(\.path).filter { $0.starts(with: ["mcp_servers", name]) }.map { Array($0.dropFirst(2)) }
            let variables = keys.filter { $0.count == 2 && $0[0] == "env" }.map { $0[1] } + (strings[["bearer_token_env_var"]].map { [$0] } ?? [])
            let headers = keys.filter { $0.count == 2 && ($0[0] == "http_headers" || $0[0] == "env_http_headers") }.map { $0[1] }
            return McpServer(
                name: name, source: ConfigTarget.codexConfig.rawValue,
                transport: transport(strings[["type"]], hasCommand: strings[["command"]] != nil, hasURL: strings[["url"]] != nil),
                target: target(command: strings[["command"]], url: strings[["url"]]),
                environment: variables.sorted(), headers: headers.sorted())
        }
    }

    // MARK: - Text

    /// A server as one line of at most `maxLineBytes`. Every name is cleaned, cut and
    /// stripped of anything token-shaped; at most `maxListedNames` names are listed of each kind.
    static func line(_ server: McpServer) -> String {
        var parts = [shown(server.name), server.source, server.transport, shown(server.target)]
        if !server.environment.isEmpty { parts.append("env: " + list(server.environment)) }
        if !server.headers.isEmpty { parts.append("headers: " + list(server.headers)) }
        return SupervisorText.bounded(parts.joined(separator: " · "), maxBytes: maxLineBytes)
    }

    private static func shown(_ name: String) -> String {
        let shown = ConfigRedactor.shownName(name, maxBytes: maxNameBytes)
        return shown.isEmpty ? "?" : shown
    }

    private static func list(_ names: [String]) -> String {
        let listed = names.prefix(maxListedNames).map(shown).joined(separator: ", ")
        return names.count > maxListedNames ? listed + ", … \(names.count - maxListedNames) more" : listed
    }
}
