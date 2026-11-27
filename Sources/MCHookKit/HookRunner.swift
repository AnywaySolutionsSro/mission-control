import Foundation
import MCProtocol

/// The logic of `mc-hook`, the command hook Claude Code runs.
///
/// Fail safe: every invalid input or failure yields `HookOutput.noDecision` (empty stdout,
/// exit 0), so Claude shows its normal prompt. Nothing here ever allows on error.
public struct HookRunner {
    static let sessionVariable = "MC_SESSION_ID"
    static let socketVariable = "MC_HOOK_SOCKET"
    static let maxSessionIdBytes = 256

    /// Entry point for the executable: `mc-hook <kind>`, hook JSON on `input`.
    public static func runCommand(
        arguments: [String],
        environment: [String: String],
        input: FileHandle
    ) async -> HookOutput {
        await run(
            kind: arguments.dropFirst().first ?? "",
            stdin: readInput(from: input),
            env: environment,
            transport: UnixSocketHookTransport(path: environment[socketVariable] ?? "")
        )
    }

    /// Reads at most one byte more than the line cap, so oversize input is detectable
    /// without reading an unbounded stream. A read error yields empty data.
    public static func readInput(from handle: FileHandle) -> Data {
        (try? handle.read(upToCount: LineCodec.maxLineBytes + 1)) ?? Data()
    }

    /// Validates the hook input, relays it and turns the host's reply into hook output.
    ///
    /// - `permissionRequest`: one `requestId` per invocation, re-sent on every retry so the
    ///   host can dedupe. Transport errors are retried after `retryDelay`, at most `maxAttempts`
    ///   sends in total (at least one).
    /// - `notification`, `stop`, `stopFailure`: sent once; the reply and errors are ignored.
    public static func run(
        kind: String,
        stdin: Data,
        env: [String: String],
        transport: any HookTransport,
        retryDelay: Duration = .seconds(2),
        maxAttempts: Int = .max
    ) async -> HookOutput {
        guard let envelope = envelope(kind: kind, stdin: stdin, env: env) else { return .noDecision }
        switch envelope.kind {
        case .permissionRequest:
            let reply = await send(envelope, via: transport, retryDelay: retryDelay, maxAttempts: maxAttempts)
            guard let reply, let verdict = reply.verdict else { return .noDecision }
            return .permissionDecision(verdict, message: reply.message)
        case .notification, .stop, .stopFailure:
            _ = try? await transport.send(envelope)
            return .noDecision
        }
    }

    static func envelope(kind: String, stdin: Data, env: [String: String]) -> HookEnvelope? {
        guard let kind = HookKind(rawValue: kind),
              let sessionId = env[sessionVariable],
              (1...maxSessionIdBytes).contains(sessionId.utf8.count),
              let socket = env[socketVariable], !socket.isEmpty,
              let payload = try? LineCodec.decode(JSONValue.self, from: stdin),
              case .object = payload
        else { return nil }
        return HookEnvelope(kind: kind, sessionId: sessionId, requestId: UUID(), payload: payload)
    }

    /// The first reply, or `nil` once attempts run out or the task is cancelled.
    private static func send(
        _ envelope: HookEnvelope,
        via transport: any HookTransport,
        retryDelay: Duration,
        maxAttempts: Int
    ) async -> HookReply? {
        var attempt = 1
        while true {
            do {
                return try await transport.send(envelope)
            } catch {
                guard attempt < maxAttempts else { return nil }
                attempt += 1
                do {
                    try await Task.sleep(for: retryDelay)
                } catch {
                    return nil
                }
            }
        }
    }
}
