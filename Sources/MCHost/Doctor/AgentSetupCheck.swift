import Darwin
import Foundation
import MCProtocol

/// What the host's check-up of the agents' setup found.
struct AgentSetupReport: Equatable, Sendable {
    struct Problem: Equatable, Sendable {
        let code: String
        let text: String
    }

    /// Host-made lines for the model, the problems included, at most `AgentSetupCheck.maxBytes`.
    let lines: [String]
    /// At most `AgentSetupCheck.maxProblems`, by kind in `AgentSetupCheck.codes`' order.
    let problems: [Problem]
}

/// The host's own check-up in one call (spec §15.2, `agent_setup`): the CLIs, the attached
/// project's folder trust, each config file, counts of hooks and MCP servers, and the
/// problems the host can see without a model. It reads; it never runs a hook.
enum AgentSetupCheck {
    static let maxBytes = 8 << 10
    static let maxProblems = 50
    static let maxShownBytes = 200

    static let hookFileMissing = "hook-file-missing"
    static let hookNotExecutable = "hook-not-executable"
    static let sameKey = "same-key-in-user-and-project"
    /// Every problem code, in the order problems are listed.
    static let codes = [
        hookFileMissing, hookNotExecutable, ConfigValidity.unknownHookEvent, ConfigValidity.invalidJSON, ConfigValidity.invalidConfig, sameKey,
    ]

    static func run(roots: AgentConfigRoots, agents: [AgentStatus]) -> AgentSetupReport {
        // Each config file is read once here; the catalog below reads from these bytes.
        let read = ConfigTarget.allCases.compactMap { target in roots.path(of: target).map { (target: target, path: $0, file: roots.file(target)) } }
        let catalog = McpCatalog.snapshot(roots: roots) { target in read.first { $0.target == target }.flatMap { try? $0.file.get().data } }
        var lines = agentLines(agents) + [trustLine(roots, catalog)]
        var found: [AgentSetupReport.Problem] = []
        var settings: [(target: ConfigTarget, members: [String: JSONValue])] = []
        for (target, path, result) in read {
            let file = file(target, at: path, read: result, roots: roots)
            lines.append(file.line)
            found += file.issues.map { issue in
                // An event the host does not know is told as such, not as a fault of the file.
                let note = issue.code == ConfigValidity.unknownHookEvent ? " (\(ConfigValidity.unknownNote))" : ""
                return AgentSetupReport.Problem(code: issue.code, text: target.rawValue + ": " + issue.text + note)
            }
            settings.append((target, file.members))
        }
        let hooks = [AgentKind.claude, .codex].map { HookCatalog.hooks($0, roots: roots) }
        lines.append("hooks: claude \(hooks[0].count) · codex \(hooks[1].count)")
        lines.append("mcp servers: \(catalog.servers.count)")
        found += hooks.flatMap { $0.flatMap { hookProblems($0, roots: roots) } } + sameKeys(settings)
        let all = codes.flatMap { code in found.filter { $0.code == code } }
        let problems = Array(all.prefix(maxProblems))
        return AgentSetupReport(lines: lines + problemLines(problems, of: all.count, after: lines), problems: problems)
    }

    // MARK: - Agents

    private static func agentLines(_ agents: [AgentStatus]) -> [String] {
        let known = agents.filter { $0.agent == .claude || $0.agent == .codex }
        guard !known.isEmpty else { return ["agents: not known yet"] }
        return known.map { status in
            guard status.installed else { return "\(status.agent.rawValue): not installed" }
            let isCodex = status.agent == .codex
            let version = status.version ?? ""
            let isSupported = isCodex
                ? (try? CodexVersionGate.check(versionOutput: version).get()) != nil
                : AgentVersion.parse(version).map { $0 >= ClaudeLaunch.minimumVersion } ?? false
            let needs = isCodex ? CodexVersionGate.supported : ClaudeSession.supportedVersions
            let signIn = status.loggedIn.map { $0 ? "signed in" : "not signed in" } ?? "sign-in unknown"
            return [
                "\(status.agent.rawValue): " + (version.isEmpty ? "version unknown" : SupervisorText.line(version, maxBytes: maxShownBytes)),
                status.usable ? nil : "does not run", isSupported ? "supported" : "not supported (needs \(needs))", signIn,
            ].compactMap { $0 }.joined(separator: " · ")
        }
    }

    private static func trustLine(_ roots: AgentConfigRoots, _ catalog: McpSnapshot) -> String {
        guard roots.project != nil else { return "folder trust: no project attached" }
        func word(_ trusted: Bool?) -> String {
            trusted.map { $0 ? "trusted" : "not trusted" } ?? "not recorded"
        }
        return "folder trust: claude \(word(catalog.claudeTrusted)) · codex \(word(catalog.codexTrusted))"
    }

    // MARK: - Files

    /// One config file: its line, what its validity check found, and, for a JSON object,
    /// its top-level members.
    private static func file(
        _ target: ConfigTarget, at path: String, read: Result<(data: Data, modified: Date), AgentConfigRoots.ReadFailure>, roots: AgentConfigRoots
    ) -> (line: String, issues: [ConfigValidity.Issue], members: [String: JSONValue]) {
        let place = "\(target.rawValue): " + shown(roots.tilde(path))
        switch read {
        case .failure(.missing): return ("\(target.rawValue): missing", [], [:])
        case .failure(.tooLarge): return (place + " · too large to read", [], [:])
        case .failure: return (place + " · cannot be read", [], [:])
        case .success(let file):
            let facts = place + " · \(file.data.count) bytes · modified " + ISO8601DateFormatter().string(from: file.modified)
            // The scanner is not a parser: what it cannot read is told by `check_agent_config`, not called a problem here.
            guard !target.isToml else { return (facts + " · scanned as lines", [], [:]) }
            let issues = ConfigValidity.issues(in: file.data, target: target)
            let broken = issues.first { $0.code == ConfigValidity.invalidJSON }
            var members: [String: JSONValue] = [:]
            if case .object(let top)? = try? JSONDecoder().decode(JSONValue.self, from: file.data) { members = top }
            return (facts + " · " + (broken?.text ?? "valid"), issues, members)
        }
    }

    /// A top-level key with a plain value (not a list or an object, which the agent merges)
    /// in the user's Claude settings and in one of the project's.
    private static func sameKeys(_ settings: [(target: ConfigTarget, members: [String: JSONValue])]) -> [AgentSetupReport.Problem] {
        func plainKeys(_ target: ConfigTarget) -> [String] {
            settings.filter { $0.target == target }.flatMap { $0.members.filter { isPlain($0.value) }.keys }
        }
        let user = Set(plainKeys(.claudeUserSettings))
        return [ConfigTarget.claudeProjectSettings, .claudeProjectLocalSettings].flatMap { target in
            plainKeys(target).filter(user.contains).sorted().map { key in
                AgentSetupReport.Problem(
                    code: sameKey,
                    text: "\"\(ConfigRedactor.shownName(key))\" is set in \(ConfigTarget.claudeUserSettings.rawValue) and \(target.rawValue)")
            }
        }
    }

    private static func isPlain(_ value: JSONValue) -> Bool {
        switch value {
        case .object, .array: false
        default: true
        }
    }

    // MARK: - Hooks

    /// A file a hook's command names that does not exist, and a command whose own program
    /// is a file that is not executable. Only files the doctor may read are looked at.
    private static func hookProblems(_ hook: HookEntry, roots: AgentConfigRoots) -> [AgentSetupReport.Problem] {
        let program = HookCatalog.program(of: hook.command)
        let subject = "\(hook.agent.rawValue) hook \(hook.index) (\(ConfigRedactor.shownName(hook.event)))"
        return HookCatalog.scriptPaths(in: hook.command).compactMap { written in
            guard let path = roots.expand(written), !roots.isForbidden(path) else { return nil }
            switch roots.resolve(path) {
            case .failure(.missing):
                return AgentSetupReport.Problem(code: hookFileMissing, text: "\(subject) names \(shown(roots.tilde(path))), which does not exist")
            case .success(let resolved) where written == program && access(resolved, X_OK) != 0:
                return AgentSetupReport.Problem(code: hookNotExecutable, text: "\(subject) runs \(shown(roots.tilde(path))), which is not executable")
            default:
                return nil
            }
        }
    }

    // MARK: - Text

    /// A path or version as one clean line with no token in it.
    private static func shown(_ text: String) -> String {
        ConfigRedactor.hideTokens(SupervisorText.line(text, maxBytes: maxShownBytes))
    }

    /// The problems as lines, as many as fit in `maxBytes` after `lines`; a last line counts
    /// those not listed.
    private static func problemLines(_ problems: [AgentSetupReport.Problem], of total: Int, after lines: [String]) -> [String] {
        guard !problems.isEmpty else { return ["problems: none found"] }
        var listed = ["problems:"]
        // A newline per line, and room for the counting line.
        var bytes = lines.reduce(0) { $0 + $1.utf8.count + 1 } + 64
        for problem in problems {
            let line = "- \(problem.code): \(problem.text)"
            guard bytes + line.utf8.count + 1 <= maxBytes else { break }
            bytes += line.utf8.count + 1
            listed.append(line)
        }
        let unlisted = total - (listed.count - 1)
        return unlisted > 0 ? listed + ["… \(unlisted) more problems"] : listed
    }
}
