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

/// What one call read of the project's `.mcp.json`, `~/.claude.json` and
/// `~/.codex/config.toml`, each once.
struct McpSnapshot: Equatable, Sendable {
    let servers: [McpServer]
    /// Whether each agent's own file trusts the attached project's folder; nil when it does not say.
    let claudeTrusted: Bool?
    let codexTrusted: Bool?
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
        lines(snapshot(roots: roots).servers)
    }

    static func lines(_ servers: [McpServer]) -> [String] {
        let lines = servers.prefix(maxServers).map(line)
        return servers.count > maxServers ? lines + ["… \(servers.count - maxServers) more servers not shown"] : lines
    }

    /// How many servers are configured, listed or not.
    static func count(roots: AgentConfigRoots) -> Int {
        snapshot(roots: roots).servers.count
    }

    /// Reads the three files once each.
    static func snapshot(roots: AgentConfigRoots) -> McpSnapshot {
        snapshot(roots: roots) { try? roots.read($0).get() }
    }

    /// The servers of the project's `.mcp.json`, then `~/.claude.json` (the user's and the
    /// project's own), then `~/.codex/config.toml`, by name within each; and what the two
    /// user files say of the project's trust. `read` gives a target's bytes, so a caller
    /// that has read them already does not read them again.
    static func snapshot(roots: AgentConfigRoots, read: (ConfigTarget) -> Data?) -> McpSnapshot {
        var found: [McpServer] = []
        if let json = read(.projectMcp).flatMap({ try? JSONDecoder().decode(JSONValue.self, from: $0) }) {
            found += servers(in: json["mcpServers"], source: ConfigTarget.projectMcp.rawValue)
        }
        let claude = claudeUserFile(roots: roots)
        if let claude { found += claude.servers + claude.projectServers }
        var codexTrusted: Bool?
        if let scan = read(.codexConfig).flatMap({ String(data: $0, encoding: .utf8) }).map(TomlScanner.scan) {
            found += codexServers(in: scan)
            codexTrusted = roots.project.flatMap { scan.strings(under: ["projects", $0])[["trust_level"]] }.map { $0 == "trusted" }
        }
        return McpSnapshot(servers: found, claudeTrusted: claude?.trusted, codexTrusted: codexTrusted)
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

    /// The file name of the command's first word (a command may carry its arguments), or
    /// the URL's host.
    private static func target(command: String?, url: String?) -> String {
        if let command { return HookCatalog.words(of: command).first.map { ($0 as NSString).lastPathComponent } ?? "?" }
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
            // It should name a variable; a file may hold the token itself there.
            let bearer = strings[["bearer_token_env_var"]].map { isVariableName($0) ? $0 : ConfigRedactor.redacted }
            let variables = keys.filter { $0.count == 2 && $0[0] == "env" }.map { $0[1] } + (bearer.map { [$0] } ?? [])
            let headers = keys.filter { $0.count == 2 && ($0[0] == "http_headers" || $0[0] == "env_http_headers") }.map { $0[1] }
            return McpServer(
                name: name, source: ConfigTarget.codexConfig.rawValue,
                transport: transport(strings[["type"]], hasCommand: strings[["command"]] != nil, hasURL: strings[["url"]] != nil),
                target: target(command: strings[["command"]], url: strings[["url"]]),
                environment: variables.sorted(), headers: headers.sorted())
        }
    }

    /// `^[A-Z_][A-Z0-9_]{0,63}$`: an environment variable's name as it is conventionally written.
    static func isVariableName(_ text: String) -> Bool {
        guard let first = text.first, text.count <= 64, first == "_" || (first.isASCII && first.isUppercase) else { return false }
        return text.allSatisfy { $0 == "_" || ($0.isASCII && ($0.isUppercase || $0.isNumber)) }
    }

    // MARK: - Text

    /// A server as one line of at most `maxLineBytes`. Every name is cleaned, cut and
    /// stripped of anything token-shaped; at most `maxListedNames` names are listed of each kind.
    static func line(_ server: McpServer) -> String {
        let target = SupervisorText.bounded(ConfigRedactor.shownText(server.target), maxBytes: maxNameBytes)
        var parts = [shown(server.name), server.source, server.transport, target.isEmpty ? "?" : target]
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
