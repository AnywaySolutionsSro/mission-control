import Foundation
import MCProtocol

/// `mc-hook codex <Event>`: the command hook Codex sessions run.
///
/// The Codex payload is reduced to checked fields (`CodexHookPayload`) and then relayed
/// exactly like a Claude hook (`HookRunner.run`), so permission requests reach the host's
/// one decision flow and every failure is "no decision": empty stdout, exit 0, and Codex
/// falls back to its own approval prompt. Codex reads the same decision JSON Claude does
/// (`{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{…}}}`).
public enum CodexHookRunner {
    /// The first argument that selects Codex mode.
    public static let mode = "codex"

    /// `arguments` is the whole command line: `mc-hook codex <Event>`.
    public static func runCommand(
        arguments: [String],
        environment: [String: String],
        input: FileHandle,
        home: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) async -> HookOutput {
        await run(
            event: arguments.dropFirst(2).first ?? "",
            stdin: HookRunner.readInput(from: input),
            env: environment,
            home: home,
            transport: UnixSocketHookTransport(path: environment[HookRunner.socketVariable] ?? "")
        )
    }

    public static func run(
        event rawEvent: String,
        stdin: Data,
        env: [String: String],
        home: String,
        transport: any HookTransport,
        retryDelay: Duration = .seconds(2),
        maxAttempts: Int = .max,
        maxRetryDuration: Duration = HookRunner.defaultMaxRetryDuration
    ) async -> HookOutput {
        guard let event = CodexHookEvent(rawValue: rawEvent),
              let payload = try? LineCodec.decode(JSONValue.self, from: stdin),
              let normalized = CodexHookPayload.normalize(event, payload: payload, home: home),
              let line = try? LineCodec.encode(normalized)
        else { return .noDecision }
        return await HookRunner.run(
            kind: event.kind.rawValue, stdin: line, env: env, transport: transport,
            retryDelay: retryDelay, maxAttempts: maxAttempts, maxRetryDuration: maxRetryDuration,
            clock: ContinuousClock(), lifecycleIsChecked: true
        )
    }
}
