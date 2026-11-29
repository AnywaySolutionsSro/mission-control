import Foundation
import MCProtocol

/// The validity check of a config target (spec §15.2): the one a proposed change will have
/// to pass, run here on the file as it is. It reads bytes it is given and nothing else.
enum ConfigValidity {
    /// One finding: a code the host's check-up sorts by, and a sentence.
    struct Issue: Equatable, Sendable {
        let code: String
        let text: String
    }

    static let invalidJSON = "invalid-json"
    static let unknownHookEvent = "unknown-hook-event"
    static let invalidConfig = "invalid-config"

    /// Said wherever an unknown event is listed.
    static let unknownNote = "an unknown event is not an error: the host's list of events may be out of date"

    static let maxProblems = 50
    static let maxProblemBytes = 200
    static let maxNameBytes = 80

    /// The hook events the host knows for each agent. The lists were written from knowledge
    /// of the two CLIs, not read from them, and a CLI can add events: an event outside its
    /// agent's set is reported as unknown (`unknownNote`), never as an error, and never
    /// makes a file invalid.
    static let knownHookEvents: [AgentKind: Set<String>] = [.claude: claudeEvents, .codex: codexEvents]
    static let claudeEvents: Set<String> = [
        "PreToolUse", "PostToolUse", "PostToolUseFailure", "PermissionRequest", "PermissionDenied", "Notification",
        "UserPromptSubmit", "Stop", "StopFailure", "SubagentStart", "SubagentStop", "PreCompact", "PostCompact",
        "SessionStart", "SessionEnd", "Setup", "TeammateIdle", "TaskCreated", "TaskCompleted", "InstructionsLoaded",
        "ConfigChange", "CwdChanged", "FileChanged", "WorktreeCreate", "WorktreeRemove", "Elicitation", "ElicitationResult",
    ]
    static let codexEvents: Set<String> = ["SessionStart", "PreToolUse", "PermissionRequest", "PostToolUse", "UserPromptSubmit", "Stop"]

    /// What is wrong with a target's bytes, each with its place; empty when nothing is.
    /// At most `maxProblems`, then a line counting the rest. Names taken from the file are
    /// cleaned and cut, and nothing of a value is repeated.
    static func problems(in data: Data, target: ConfigTarget) -> [String] {
        let all = issues(in: data, target: target).map(\.text)
        return all.count > maxProblems ? all.prefix(maxProblems) + ["… \(all.count - maxProblems) more problems"] : all
    }

    static func issues(in data: Data, target: ConfigTarget) -> [Issue] {
        guard !target.isToml else { return toml(data) }
        let json: JSONValue
        do {
            json = try JSONDecoder().decode(JSONValue.self, from: data)
        } catch {
            return [Issue(code: invalidJSON, text: "invalid JSON" + place(of: error))]
        }
        guard case .object = json else { return [issue("the top level is not an object")] }
        // Of the JSON targets only Codex's hooks file is not Claude's.
        return target == .projectMcp ? servers(json["mcpServers"]) : hooks(json["hooks"], known: target == .codexHooks ? codexEvents : claudeEvents)
    }

    // MARK: - JSON

    private static let placePattern = try! NSRegularExpression(pattern: #"line \d{1,9}, column \d{1,9}"#)

    /// " (line 3, column 5)" when the decoder's error says where. Nothing else of the
    /// error's text is used: it can quote the file.
    private static func place(of error: any Error) -> String {
        let text = String(describing: error) as NSString
        guard let match = placePattern.firstMatch(in: text as String, range: NSRange(location: 0, length: text.length)) else { return "" }
        return " (" + text.substring(with: match.range) + ")"
    }

    private static func issue(_ text: String, code: String = invalidConfig) -> Issue {
        Issue(code: code, text: SupervisorText.bounded(text, maxBytes: maxProblemBytes))
    }

    private static func name(_ text: String) -> String {
        ConfigRedactor.shownName(text, maxBytes: maxNameBytes)
    }

    /// `hooks` is an object of event → list of groups; a group is an object with an
    /// optional string `matcher` and a list `hooks`; a hook is an object whose `type`, if
    /// any, is a string, whose `command` is a string when its type is `command` or absent,
    /// and whose `timeout`, if any, is a number.
    private static func hooks(_ value: JSONValue?, known: Set<String>) -> [Issue] {
        guard let value else { return [] }
        guard case .object(let events) = value else { return [issue("hooks is not an object")] }
        var found: [Issue] = []
        for (event, groups) in events.sorted(by: { $0.key < $1.key }) {
            let place = "hooks." + name(event)
            if !known.contains(event) { found.append(issue("unknown hook event \"\(name(event))\"", code: unknownHookEvent)) }
            guard case .array(let groups) = groups else {
                found.append(issue(place + " is not a list"))
                continue
            }
            for (index, group) in groups.enumerated() {
                found += self.group(group, at: place + "[\(index)]")
            }
        }
        return found
    }

    private static func group(_ group: JSONValue, at place: String) -> [Issue] {
        guard case .object(let fields) = group else { return [issue(place + " is not an object")] }
        var found: [Issue] = []
        if let matcher = fields["matcher"], matcher.stringValue == nil { found.append(issue(place + ".matcher is not a string")) }
        guard case .array(let hooks)? = fields["hooks"] else { return found + [issue(place + ".hooks is not a list")] }
        for (index, hook) in hooks.enumerated() {
            let at = place + ".hooks[\(index)]"
            guard case .object(let fields) = hook else {
                found.append(issue(at + " is not an object"))
                continue
            }
            if let type = fields["type"], type.stringValue == nil {
                found.append(issue(at + ".type is not a string"))
                continue
            }
            // A hook without a type is a command, as one with the type "command" is.
            let isCommand = fields["type"].map { $0 == .string("command") } ?? true
            if isCommand, fields["command"]?.stringValue == nil { found.append(issue(at + ".command is not a string")) }
            if let timeout = fields["timeout"], !isNumber(timeout) { found.append(issue(at + ".timeout is not a number")) }
        }
        return found
    }

    private static func isNumber(_ value: JSONValue) -> Bool {
        if case .number = value { return true }
        return false
    }

    /// `mcpServers` is an object of name → object with a string `command` or a string `url`.
    private static func servers(_ value: JSONValue?) -> [Issue] {
        guard let value else { return [] }
        guard case .object(let servers) = value else { return [issue("mcpServers is not an object")] }
        return servers.sorted { $0.key < $1.key }.compactMap { server, definition in
            let place = "mcpServers." + name(server)
            guard case .object(let fields) = definition else { return issue(place + " is not an object") }
            let isRunnable = fields["command"]?.stringValue != nil || fields["url"]?.stringValue != nil
            return isRunnable ? nil : issue(place + " has no command or url")
        }
    }

    // MARK: - TOML

    /// The lines `TomlScanner` cannot read. It is a scanner, not a parser: a file with none
    /// may still be one Codex rejects.
    private static func toml(_ data: Data) -> [Issue] {
        guard let text = String(data: data, encoding: .utf8) else { return [issue("the file is not UTF-8 text")] }
        return TomlScanner.scan(text).items.compactMap { item in
            guard case .unknown(let line) = item else { return nil }
            return issue("line \(line) is not a table, a key or a comment")
        }
    }
}
