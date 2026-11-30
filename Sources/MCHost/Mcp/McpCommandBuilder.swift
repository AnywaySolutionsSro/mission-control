import Foundation
import MCProtocol

/// One run of an agent's CLI for an MCP change: the arguments it gets (after the program),
/// what it reads on its standard input, and the same masked for the user.
struct McpInvocation: Sendable, Equatable {
    /// The arguments, one per element, values included. Never logged.
    let args: [String]
    /// What the CLI reads on stdin, values included; nil when it reads nothing. Never logged.
    let input: Data?
    /// The command as shown: the program's name, then `args` with every value masked.
    let shown: [String]
    /// `input` as shown, values masked.
    let shownInput: String?
}

/// Builds the agents' own commands for an MCP change (owner ruling: Octopod changes MCP
/// servers only through `claude mcp …` and `codex mcp …`, never by writing their files).
///
/// - Every argument is an element of an array: nothing passes through a shell.
/// - Claude gets a new server as JSON on stdin (`claude mcp add-json -s <scope> <name> -`),
///   so its secrets are not in the process list and its variadic `-e`/`-H` options cannot
///   swallow the name.
/// - Codex takes its variables as `--env NAME=VALUE` before `--`, and the program after it.
/// - The spec must already have passed `McpValidation.problem`: nothing here checks it again.
enum McpCommandBuilder {
    enum Step: Sendable, Equatable {
        case add(McpServerSpec)
        case remove(name: String, scope: McpScope)
    }

    /// The steps of `change` in the order they run. An edit that keeps the name and the scope
    /// removes first (Claude refuses a second server of one name in one scope; Codex's add
    /// replaces it). Any other edit adds first, so a refused add leaves the old server.
    static func steps(_ change: McpChange, agent: AgentKind) -> [Step] {
        switch change {
        case .add(let spec):
            return [.add(spec)]
        case .remove(let name, let scope):
            return [.remove(name: name, scope: scope)]
        case .replace(let name, let scope, let spec):
            guard name == spec.name, agent == .codex || scope == spec.scope else {
                return [.add(spec), .remove(name: name, scope: scope)]
            }
            return agent == .codex ? [.add(spec)] : [.remove(name: name, scope: scope), .add(spec)]
        }
    }

    static func invocation(_ step: Step, agent: AgentKind) -> McpInvocation {
        switch (step, agent) {
        case (.add(let spec), .claude): claudeAdd(spec)
        case (.remove(let name, let scope), .claude): claudeRemove(name, scope)
        case (.add(let spec), _): codexAdd(spec)
        case (.remove(let name, _), _): codexRemove(name)
        }
    }

    /// The program's name as the user knows it.
    static func program(_ agent: AgentKind) -> String {
        agent == .codex ? "codex" : "claude"
    }

    // MARK: Claude

    static func claudeAdd(_ spec: McpServerSpec) -> McpInvocation {
        let args = ["mcp", "add-json", "-s", spec.scope.rawValue, spec.name, "-"]
        return McpInvocation(
            args: args, input: Data(claudeJSON(spec, masked: false).utf8), shown: ["claude"] + args,
            shownInput: claudeJSON(spec, masked: true))
    }

    static func claudeRemove(_ name: String, _ scope: McpScope) -> McpInvocation {
        let args = ["mcp", "remove", "-s", scope.rawValue, name]
        return McpInvocation(args: args, input: nil, shown: ["claude"] + args, shownInput: nil)
    }

    /// `{"type":"stdio","command":…,"args":[…],"env":{…}}` or `{"type":"http","url":…,
    /// "headers":{…}}`, keys sorted. A setting without a value is left out; the caller fills
    /// every value before it runs a step.
    static func claudeJSON(_ spec: McpServerSpec, masked: Bool) -> String {
        var object: [String: JSONValue] = ["type": .string(spec.transport.rawValue)]
        switch spec.transport {
        case .stdio:
            object["command"] = .string(spec.command ?? "")
            object["args"] = .array(spec.args.map(JSONValue.string))
            if !spec.env.isEmpty { object["env"] = settings(spec.env, masked: masked) }
        case .http, .sse, .unknown:
            object["url"] = .string(spec.url ?? "")
            if !spec.headers.isEmpty { object["headers"] = settings(spec.headers, masked: masked) }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        // A `JSONValue` of strings, arrays and objects always encodes.
        return (try? encoder.encode(JSONValue.object(object))).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    private static func settings(_ settings: [McpSetting], masked: Bool) -> JSONValue {
        .object(Dictionary(uniqueKeysWithValues: settings.compactMap { setting in
            setting.value.map { (setting.name, JSONValue.string(masked ? McpCommandText.mask : $0)) }
        }))
    }

    // MARK: Codex

    static func codexAdd(_ spec: McpServerSpec) -> McpInvocation {
        let head = ["mcp", "add", spec.name]
        switch spec.transport {
        case .stdio:
            let env = spec.env.compactMap { setting in setting.value.map { (setting.name, $0) } }
            let tail = ["--", spec.command ?? ""] + spec.args
            let args = head + env.flatMap { ["--env", $0.0 + "=" + $0.1] } + tail
            let shown = ["codex"] + head + env.flatMap { ["--env", $0.0 + "=" + McpCommandText.mask] } + tail
            return McpInvocation(args: args, input: nil, shown: shown, shownInput: nil)
        case .http, .sse, .unknown:
            let args = head + ["--url", spec.url ?? ""]
            return McpInvocation(args: args, input: nil, shown: ["codex"] + args, shownInput: nil)
        }
    }

    static func codexRemove(_ name: String) -> McpInvocation {
        let args = ["mcp", "remove", name]
        return McpInvocation(args: args, input: nil, shown: ["codex"] + args, shownInput: nil)
    }

    // MARK: Reading

    /// `claude mcp list` / `codex mcp list --json`.
    static func listArgs(_ agent: AgentKind) -> [String] {
        agent == .codex ? ["mcp", "list", "--json"] : ["mcp", "list"]
    }

    /// `claude mcp get <name>` / `codex mcp get <name> --json`. The name passed the CLI's rules.
    static func getArgs(_ name: String, agent: AgentKind) -> [String] {
        agent == .codex ? ["mcp", "get", name, "--json"] : ["mcp", "get", name]
    }
}
