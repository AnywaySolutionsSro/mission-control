import Foundation

/// The rules a server's settings must meet before Octopod hands them to an agent's CLI. The
/// client checks them to show the problem in the form; the host checks them again before it
/// builds a command, and refuses anything that fails. Every rule is a size cap first and a
/// character check second, so nothing large is scanned.
public enum McpValidation {
    public static let maxNameBytes = 64
    public static let maxCommandBytes = 1_024
    public static let maxArgs = 64
    public static let maxArgBytes = 4_096
    public static let maxSettings = 64
    public static let maxSettingNameBytes = 128
    public static let maxValueBytes = 8_192
    public static let maxURLBytes = 2_048

    private static let claudeName = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-".unicodeScalars)
    /// Codex also takes `:`, `@`, `/` and `.` (its own message for a bad name says so).
    private static let codexName = claudeName.union(":@/.".unicodeScalars)
    private static let envName = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_".unicodeScalars)
    /// RFC 9110 token characters.
    private static let headerName = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789!#$%&'*+.^_`|~-".unicodeScalars)

    /// True when `name` is a server name the CLI of `agent` takes and that cannot be read as
    /// an option: 1–64 bytes of the agent's characters, not starting with `-`.
    public static func isServerName(_ name: String, agent: AgentKind) -> Bool {
        guard !name.isEmpty, name.utf8.count <= maxNameBytes, !name.hasPrefix("-") else { return false }
        switch agent {
        case .claude: return name.unicodeScalars.allSatisfy(claudeName.contains)
        case .codex: return name.unicodeScalars.allSatisfy(codexName.contains)
        case .unknown: return false
        }
    }

    /// The scopes `agent`'s CLI writes. Codex writes its user configuration only.
    public static func scopes(for agent: AgentKind) -> [McpScope] {
        switch agent {
        case .claude: McpScope.allCases
        case .codex: [.user]
        case .unknown: []
        }
    }

    /// The transports `agent`'s CLI adds. Codex adds no SSE server.
    public static func transports(for agent: AgentKind) -> [McpTransport] {
        switch agent {
        case .claude: McpTransport.allCases
        case .codex: [.stdio, .http]
        case .unknown: []
        }
    }

    /// The first problem with `spec` for `agent`, in the user's words; nil when it may be
    /// handed to the CLI. `keeping` allows a setting without a value (an edit that keeps it).
    /// `userOnly`: no project is named, so only the user's own scope can be written.
    public static func problem(with spec: McpServerSpec, agent: AgentKind, keeping: Bool = false, userOnly: Bool = false) -> String? {
        guard isServerName(spec.name, agent: agent) else { return nameProblem(agent) }
        guard scopes(for: agent).contains(spec.scope), !userOnly || spec.scope == .user else { return "Choose where the server is kept." }
        if let problem = bearerProblem(spec, agent: agent) { return problem }
        guard transports(for: agent).contains(spec.transport) else { return "This agent can't add a server of that kind." }
        switch spec.transport {
        case .stdio:
            return stdioProblem(spec) ?? settingsProblem(spec.env, isHeader: false, keeping: keeping)
        // `unknown` is never among `transports(for:)`: it was refused above.
        case .http, .sse, .unknown:
            if agent == .codex, !spec.headers.isEmpty { return "Codex takes no headers from Octopod. Remove them." }
            return remoteProblem(spec) ?? settingsProblem(spec.headers, isHeader: true, keeping: keeping) ?? plainHttpProblem(spec)
        }
    }

    /// A bearer-token variable is a name, for Codex's address servers only.
    private static func bearerProblem(_ spec: McpServerSpec, agent: AgentKind) -> String? {
        guard let name = spec.bearerTokenEnvVar else { return nil }
        guard agent == .codex, spec.transport == .http else { return "Only a Codex address server reads its token from a variable." }
        return isEnvName(name) ? nil : "The token's variable name is letters, numbers and _, not starting with a number."
    }

    /// Headers (which usually carry a token) go only over https, or to this Mac.
    private static func plainHttpProblem(_ spec: McpServerSpec) -> String? {
        guard !spec.headers.isEmpty, let url = spec.url, let parts = URLComponents(string: url), parts.scheme?.lowercased() == "http",
              let host = parts.host, !loopbackHosts.contains(host.lowercased())
        else { return nil }
        return "Headers go only over https, or to this Mac (localhost). Use an https address."
    }

    static let loopbackHosts: Set<String> = ["localhost", "127.0.0.1", "::1", "[::1]"]

    public static func nameProblem(_ agent: AgentKind) -> String {
        agent == .codex
            ? "Use a name of letters, numbers, -, _, :, @, / or . (up to 64), not starting with -."
            : "Use a name of letters, numbers, - and _ (up to 64), not starting with -."
    }

    private static func stdioProblem(_ spec: McpServerSpec) -> String? {
        guard spec.url == nil, spec.headers.isEmpty else { return "A program server has no address or headers." }
        guard let command = spec.command, isCommand(command) else {
            return "Enter the program to run: one path or name, without spaces around it, not starting with -."
        }
        guard spec.args.count <= maxArgs, spec.args.allSatisfy(isArgument) else {
            return "Arguments must be at most \(maxArgs), each without control characters."
        }
        return nil
    }

    private static func remoteProblem(_ spec: McpServerSpec) -> String? {
        guard spec.command == nil, spec.args.isEmpty, spec.env.isEmpty else {
            return "A server at an address has no program, arguments or environment."
        }
        guard let url = spec.url, isURL(url) else { return "Enter an http or https address, without a user name or password." }
        return nil
    }

    private static func settingsProblem(_ settings: [McpSetting], isHeader: Bool, keeping: Bool) -> String? {
        let what = isHeader ? "header" : "environment variable"
        guard settings.count <= maxSettings else { return "Use at most \(maxSettings) \(what)s." }
        var seen: Set<String> = []
        for setting in settings {
            guard isHeader ? isHeaderName(setting.name) : isEnvName(setting.name) else {
                return isHeader ? "A header name is letters, numbers and - only." : "A variable name is letters, numbers and _, not starting with a number."
            }
            // Header names do not tell case apart; variable names do.
            guard seen.insert(isHeader ? setting.name.lowercased() : setting.name).inserted else { return "Each \(what) once." }
            guard let value = setting.value else {
                if keeping { continue }
                return "Enter a value for " + setting.name + "."
            }
            guard isValue(value) else { return "The value of \(setting.name) is too long or holds a line break or control character." }
        }
        return nil
    }

    /// A program: 1–1 024 bytes, no control character, no space at either end, not an option.
    public static func isCommand(_ command: String) -> Bool {
        guard !command.isEmpty, command.utf8.count <= maxCommandBytes, !command.hasPrefix("-") else { return false }
        guard command.trimmingCharacters(in: .whitespaces) == command else { return false }
        return !command.unicodeScalars.contains(where: isControl)
    }

    /// One argument: at most 4 096 bytes, no control character. It may start with `-`: it
    /// follows `--` (Codex) or travels in JSON (Claude).
    public static func isArgument(_ argument: String) -> Bool {
        argument.utf8.count <= maxArgBytes && !argument.unicodeScalars.contains(where: isControl)
    }

    public static func isEnvName(_ name: String) -> Bool {
        guard !name.isEmpty, name.utf8.count <= maxSettingNameBytes, let first = name.unicodeScalars.first,
              !("0"..."9").contains(first)
        else { return false }
        return name.unicodeScalars.allSatisfy(envName.contains)
    }

    public static func isHeaderName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= maxSettingNameBytes && name.unicodeScalars.allSatisfy(headerName.contains)
    }

    /// A value: at most 8 192 bytes, no line break or other control character.
    public static func isValue(_ value: String) -> Bool {
        value.utf8.count <= maxValueBytes && !value.unicodeScalars.contains(where: isControl)
    }

    /// An `http` or `https` address of printable ASCII within 2 048 bytes, with a host and
    /// no user or password.
    public static func isURL(_ text: String) -> Bool {
        guard text.utf8.count <= maxURLBytes, text.unicodeScalars.allSatisfy({ $0.value > 0x20 && $0.value < 0x7F && $0 != "\\" }),
              let parts = URLComponents(string: text), let scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https",
              parts.user == nil, parts.password == nil, let host = parts.host, !host.isEmpty
        else { return false }
        return true
    }

    static func isControl(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value < 0x20 || (0x7F...0x9F).contains(scalar.value) || scalar.properties.generalCategory == .format
    }
}
