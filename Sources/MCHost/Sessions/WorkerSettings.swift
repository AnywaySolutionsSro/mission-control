import Foundation
import MCProtocol

public enum WorkerSettingsError: Error, Equatable, Sendable {
    case hookBinaryNotAbsolute(String)
    case invalidTimeout(Int)
}

/// The per-session Claude Code settings that register the Mission Control hooks.
public enum WorkerSettings {
    private struct Command: Encodable {
        let type: String
        let command: String
        let timeout: Int
    }

    private struct Group: Encodable {
        let matcher: String
        let hooks: [Command]
    }

    private struct StatusLine: Encodable {
        let type: String
        let command: String
        let padding: Int
        let refreshInterval: Int
    }

    private struct Settings: Encodable {
        let hooks: [String: [Group]]
        let statusLine: StatusLine
    }

    /// The hooks that keep `timeoutSeconds`: a permission request waits for the user, and
    /// these kept it before the lifecycle hooks existed.
    static let waitingEvents: [(kind: HookKind, event: String)] = [
        (.permissionRequest, "PermissionRequest"),
        (.notification, "Notification"),
        (.stop, "Stop"),
        (.stopFailure, "StopFailure"),
    ]

    /// Status hooks: `mc-hook` posts them and exits within a few seconds even when the host
    /// hangs, so a short timeout only guards against the unexpected.
    static let lifecycleEvents: [(kind: HookKind, event: String)] = [
        (.sessionStart, "SessionStart"),
        (.userPromptSubmit, "UserPromptSubmit"),
        (.preToolUse, "PreToolUse"),
        (.postToolUse, "PostToolUse"),
        (.postToolUseFailure, "PostToolUseFailure"),
        (.subagentStart, "SubagentStart"),
        (.subagentStop, "SubagentStop"),
        (.preCompact, "PreCompact"),
        (.postCompact, "PostCompact"),
        (.sessionEnd, "SessionEnd"),
    ]

    public static let lifecycleTimeoutSeconds = 10
    /// Claude Code re-runs the status line this often (seconds) besides on every change,
    /// so the subscription limits stay current in a quiet session.
    public static let statusLineRefreshSeconds = 30

    /// Shape: `hooks.<Event>[].hooks[] {type: "command", command, timeout}` plus
    /// `statusLine {type: "command", command, padding, refreshInterval}`. Claude runs the
    /// commands through a shell, so the binary path is single-quoted.
    public static func make(hookBinary: URL, timeoutSeconds: Int = 86400) throws -> Data {
        let path = hookBinary.path
        guard path.hasPrefix("/") else { throw WorkerSettingsError.hookBinaryNotAbsolute(path) }
        guard timeoutSeconds > 0 else { throw WorkerSettingsError.invalidTimeout(timeoutSeconds) }
        let binary = ShellQuote.quote(path)
        var hooks: [String: [Group]] = [:]
        let timed = waitingEvents.map { ($0, timeoutSeconds) } + lifecycleEvents.map { ($0, lifecycleTimeoutSeconds) }
        for ((kind, event), timeout) in timed {
            let command = Command(type: "command", command: binary + " " + kind.rawValue, timeout: timeout)
            hooks[event] = [Group(matcher: "", hooks: [command])]
        }
        let statusLine = StatusLine(
            type: "command", command: binary + " " + HookKind.statusLine.rawValue,
            padding: 0, refreshInterval: statusLineRefreshSeconds)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(Settings(hooks: hooks, statusLine: statusLine))
    }
}
