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

    private struct Settings: Encodable {
        let hooks: [String: [Group]]
    }

    private static let events: [(kind: HookKind, event: String)] = [
        (.permissionRequest, "PermissionRequest"),
        (.notification, "Notification"),
        (.stop, "Stop"),
        (.stopFailure, "StopFailure"),
    ]

    /// Shape: `hooks.<Event>[].hooks[] {type: "command", command, timeout}`. Claude runs the
    /// command through a shell, so the binary path is single-quoted.
    public static func make(hookBinary: URL, timeoutSeconds: Int = 86400) throws -> Data {
        let path = hookBinary.path
        guard path.hasPrefix("/") else { throw WorkerSettingsError.hookBinaryNotAbsolute(path) }
        guard timeoutSeconds > 0 else { throw WorkerSettingsError.invalidTimeout(timeoutSeconds) }
        var hooks: [String: [Group]] = [:]
        for (kind, event) in events {
            let command = Command(type: "command", command: ShellQuote.quote(path) + " " + kind.rawValue, timeout: timeoutSeconds)
            hooks[event] = [Group(matcher: "", hooks: [command])]
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(Settings(hooks: hooks))
    }
}
