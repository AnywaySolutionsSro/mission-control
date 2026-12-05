import Foundation
import MCProtocol

/// What the host can say about a hook's reply without a model (spec §15.3): whether the
/// output has the shape the agent reads, and the sample a hook test sends when the doctor
/// gives none.
///
/// The verdicts name only what the output shows. An object that carries `hook_event_name`
/// is the hook's input printed back: replies never carry that field, inputs always do.
enum HookReplyShape {
    /// The field every hook input carries and no reply does.
    static let inputMarker = "hook_event_name"
    static let notFinished = "It did not finish within \(HookTestLimits.timeoutSeconds) seconds, so it was killed."
    static let notStarted = "It did not start, so there is no reply to judge."
    static let unknownAgent = "The host knows no reply shape for this agent."

    /// One sentence on `stdout` and `status` for `agent`'s hook of `event`. `status` nil:
    /// killed at the timeout.
    static func verdict(stdout: String, status: Int32?, agent: AgentKind, event: String) -> String {
        guard let status else { return notFinished }
        switch agent {
        case .codex: return codex(stdout: stdout, status: status)
        case .claude: return claude(stdout: stdout, status: status, event: event)
        case .unknown: return unknownAgent
        }
    }

    /// What the output is: nothing, the input again, one JSON object, or something else.
    enum Output: Equatable {
        case empty, echoedInput, object, other
    }

    static func output(_ stdout: String) -> Output {
        let trimmed = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .empty }
        guard case .object(let fields)? = try? JSONDecoder().decode(JSONValue.self, from: Data(trimmed.utf8)) else { return .other }
        return fields[inputMarker] == nil ? .object : .echoedInput
    }

    private static func codex(stdout: String, status: Int32) -> String {
        guard status == 0 else { return "It exited with status \(status), which Codex reports as a failed hook." }
        switch output(stdout) {
        case .empty: return "It printed nothing: Codex reads that as no reply."
        case .echoedInput: return "Codex expects one JSON reply object; this printed its input back."
        case .object: return "It printed one JSON object, the reply shape Codex reads."
        case .other: return "Codex expects one JSON reply object; this output is not one."
        }
    }

    /// Events whose plain output Claude Code adds to the model's context.
    static let claudeContextEvents: Set<String> = ["UserPromptSubmit", "SessionStart"]

    private static func claude(stdout: String, status: Int32, event: String) -> String {
        switch status {
        case 0: break
        case 2: return "It exited with status 2: Claude Code blocks the step and shows the hook's stderr to the model."
        default: return "It exited with status \(status): Claude Code shows that as a hook error and carries on."
        }
        switch output(stdout) {
        case .empty: return "It printed nothing: Claude Code carries on."
        case .echoedInput: return "It printed its input back; Claude Code reads a JSON object on stdout as the hook's reply."
        case .object: return "It printed one JSON object, which Claude Code reads as the hook's reply."
        case .other:
            return claudeContextEvents.contains(event)
                ? "The output is not JSON: for this event Claude Code adds it to the model's context."
                : "The output is not JSON: Claude Code takes it as plain text."
        }
    }

    // MARK: - Samples

    /// A made-up session id: no real session is named.
    static let sampleSession = "00000000-0000-4000-8000-000000000000"

    /// The JSON a hook of `event` gets when the doctor gives no sample: compact, keys in
    /// order, nothing real in it.
    static func defaultSample(agent: AgentKind, event: String) -> String {
        var fields: [String: JSONValue] = [
            inputMarker: .string(event), "session_id": .string(sampleSession), "cwd": .string("/tmp"),
        ]
        if agent == .codex {
            fields["turn_id"] = .string("turn-0")
        }
        for (key, value) in eventFields(event) { fields[key] = value }
        return encode(.object(fields))
    }

    private static func eventFields(_ event: String) -> [String: JSONValue] {
        let tool: [String: JSONValue] = ["tool_name": .string("Bash"), "tool_input": .object(["command": .string("ls")])]
        switch event {
        case "PreToolUse", "PermissionRequest": return tool
        case "PostToolUse", "PostToolUseFailure":
            return tool.withValue(.object(["stdout": .string("README.md")]), forKey: "tool_response")
        case "UserPromptSubmit": return ["prompt": .string("hello")]
        case "Stop", "SubagentStop": return ["stop_hook_active": .bool(false)]
        case "SessionStart": return ["source": .string("startup")]
        case "Notification": return ["message": .string("Claude needs your permission to use Bash")]
        default: return [:]
        }
    }

    /// `value` as compact JSON with sorted keys. Only for values built here or parsed from
    /// JSON text: neither holds a NaN or an infinity, the only values that do not encode.
    static func encode(_ value: JSONValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try! encoder.encode(value), as: UTF8.self)
    }
}
