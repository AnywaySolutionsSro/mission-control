import Foundation
import MCProtocol

/// The Codex hook events Mission Control registers (`mc-hook codex <Event>`).
public enum CodexHookEvent: String, CaseIterable, Sendable {
    case permissionRequest = "PermissionRequest"
    case preToolUse = "PreToolUse"
    case stop = "Stop"
    case sessionStart = "SessionStart"

    /// The envelope kind the host receives.
    var kind: HookKind {
        switch self {
        case .permissionRequest: .permissionRequest
        case .preToolUse: .preToolUse
        case .stop: .stop
        case .sessionStart: .sessionStart
        }
    }
}

/// Reduces a Codex hook payload (docs research codex.md §2) to the fields the host uses,
/// each checked. Codex writes the payload from model output, so nothing in it is trusted:
/// a field that fails its check is dropped, and a payload that cannot be used at all
/// yields `nil` (no decision).
enum CodexHookPayload {
    static let maxToolNameBytes = 256
    static let maxIdBytes = 128
    static let maxCwdBytes = 4_096
    static let maxSourceBytes = 32

    static func normalize(_ event: CodexHookEvent, payload: JSONValue) -> JSONValue? {
        guard case .object(let fields) = payload else { return nil }
        // A payload for another event means a confused or hostile caller.
        if let name = fields["hook_event_name"], name != .string(event.rawValue) { return nil }
        var out: [String: JSONValue] = ["hook_event_name": .string(event.rawValue), "agent": .string("codex")]
        out["turn_id"] = bounded(fields["turn_id"], maxBytes: maxIdBytes)
        switch event {
        case .permissionRequest, .preToolUse:
            guard let tool = bounded(fields["tool_name"], maxBytes: maxToolNameBytes) else { return nil }
            out["tool_name"] = tool
            out["tool_input"] = fields["tool_input"] ?? .null
            out["tool_use_id"] = bounded(fields["tool_use_id"], maxBytes: maxIdBytes)
            if let cwd = bounded(fields["cwd"], maxBytes: maxCwdBytes), cwd.stringValue?.hasPrefix("/") == true {
                out["cwd"] = cwd
            }
        case .stop:
            break
        case .sessionStart:
            // The Codex session id is a UUID (v7); anything else is not a session start.
            guard let id = fields["session_id"]?.stringValue, UUID(uuidString: id) != nil else { return nil }
            out["session_id"] = .string(id.lowercased())
            out["source"] = bounded(fields["source"], maxBytes: maxSourceBytes)
            // Only bounded here. Whether it is a rollout this user's Codex wrote is for the
            // host to say (`CodexRolloutPath`), which also looks at the file.
            out["transcript_path"] = HookFields.boundedPath(fields["transcript_path"]).map(JSONValue.string)
        }
        return .object(out)
    }

    /// A non-empty string of at most `maxBytes` without control characters, else `nil`.
    static func bounded(_ value: JSONValue?, maxBytes: Int) -> JSONValue? {
        guard let text = value?.stringValue, (1...maxBytes).contains(text.utf8.count),
              !HookFields.hasControlCharacters(text)
        else { return nil }
        return .string(text)
    }
}
