import Foundation
import MCProtocol
import MCSocket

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
        // `mc-hook codex <Event>`: a Codex session (CodexHookRunner).
        if arguments.dropFirst().first == CodexHookRunner.mode {
            return await CodexHookRunner.runCommand(arguments: arguments, environment: environment, input: input)
        }
        return await run(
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

    /// How long a permission request keeps retrying an unreachable host before giving up.
    public static let defaultMaxRetryDuration: Duration = .seconds(600)

    /// Validates the hook input, relays it and turns the host's reply into hook output.
    ///
    /// - `permissionRequest`: one `requestId` per invocation, re-sent on every retry so the
    ///   host can dedupe. A verdict counts only if the reply names that `requestId`. Transient
    ///   errors are retried after `retryDelay`, at most `maxAttempts` sends (at least one) and
    ///   only while `maxRetryDuration` has not passed since the hook started or since the host
    ///   last dropped a delivered request (`noReply`); terminal errors stop at once.
    /// - `notification`, `stop`, `stopFailure`: the whole input, posted once without waiting
    ///   for a reply; errors are ignored.
    /// - The other lifecycle hooks: a `LifecycleReport` (only validated fields), posted the same
    ///   way. `lifecycleIsChecked` (Codex) posts the already checked payload instead.
    /// - `statusline`: a `StatusReport`, posted the same way, and a short status line printed.
    public static func run(
        kind: String,
        stdin: Data,
        env: [String: String],
        transport: any HookTransport,
        retryDelay: Duration = .seconds(2),
        maxAttempts: Int = .max,
        maxRetryDuration: Duration = defaultMaxRetryDuration
    ) async -> HookOutput {
        await run(
            kind: kind, stdin: stdin, env: env, transport: transport, retryDelay: retryDelay,
            maxAttempts: maxAttempts, maxRetryDuration: maxRetryDuration, clock: ContinuousClock()
        )
    }

    static func run<C: Clock>(
        kind: String,
        stdin: Data,
        env: [String: String],
        transport: any HookTransport,
        retryDelay: Duration,
        maxAttempts: Int,
        maxRetryDuration: Duration,
        clock: C,
        lifecycleIsChecked: Bool = false
    ) async -> HookOutput where C.Duration == Duration {
        guard let hookKind = HookKind(rawValue: kind) else { return .noDecision }
        switch hookKind {
        case .permissionRequest:
            guard let envelope = envelope(kind: hookKind, payload: object(stdin), env: env) else { return .noDecision }
            let policy = RetryPolicy(delay: retryDelay, maxAttempts: maxAttempts, maxDuration: maxRetryDuration)
            let reply = await send(envelope, via: transport, policy: policy, clock: clock)
            guard let reply, let verdict = reply.verdict else { return .noDecision }
            // Only a question's answer may rewrite the tool's input: never any other tool's.
            let isQuestion = envelope.payload["tool_name"]?.stringValue == QuestionLimits.toolName
            return .permissionDecision(verdict, message: reply.message, updatedInput: isQuestion ? reply.updatedInput : nil)
        case .notification, .stop, .stopFailure:
            await post(envelope(kind: hookKind, payload: object(stdin), env: env), via: transport)
            return .noDecision
        case .sessionStart, .userPromptSubmit, .preToolUse, .postToolUse, .postToolUseFailure,
             .subagentStart, .subagentStop, .preCompact, .postCompact, .sessionEnd:
            // Only the validated fields travel. Input too large or malformed to read (a huge
            // tool response) still reports the event itself. A Codex payload was already
            // reduced to checked fields (`CodexHookPayload`) and travels as it is.
            let input = object(stdin)
            let payload = lifecycleIsChecked ? input : LifecycleReport(payload: input ?? .object([:])).payload
            await post(envelope(kind: hookKind, payload: payload, env: env), via: transport)
            return .noDecision
        case .statusLine:
            // The line is printed whatever happens to the relay, so the terminal keeps one.
            let report = StatusLine.report(from: object(stdin) ?? .object([:]))
            await post(envelope(kind: hookKind, payload: report.payload, env: env), via: transport)
            return HookOutput(stdout: Data((StatusLine.line(for: report) + "\n").utf8), exitCode: 0)
        }
    }

    /// Posts once without waiting for a reply; errors are ignored.
    private static func post(_ envelope: HookEnvelope?, via transport: any HookTransport) async {
        guard let envelope else { return }
        try? await transport.post(envelope)
    }

    /// Errors that retrying cannot fix: a bad socket path, a socket owned by another user,
    /// or an envelope or reply above the line cap.
    static func isTerminal(_ error: any Error) -> Bool {
        switch error {
        case SocketError.invalidPath, SocketError.pathTooLong, SocketError.peerRejected, LineCodecError.tooLarge:
            true
        default:
            false
        }
    }

    /// The hook input when it is one JSON object within the line cap, otherwise `nil`.
    static func object(_ stdin: Data) -> JSONValue? {
        guard let payload = try? LineCodec.decode(JSONValue.self, from: stdin), case .object = payload else { return nil }
        return payload
    }

    static func envelope(kind: HookKind, payload: JSONValue?, env: [String: String]) -> HookEnvelope? {
        guard let payload,
              let sessionId = env[sessionVariable],
              (1...maxSessionIdBytes).contains(sessionId.utf8.count),
              let socket = env[socketVariable], !socket.isEmpty
        else { return nil }
        return HookEnvelope(kind: kind, sessionId: sessionId, requestId: UUID(), payload: payload)
    }

    struct RetryPolicy {
        let delay: Duration
        let maxAttempts: Int
        let maxDuration: Duration
    }

    /// The first reply that is either "no decision" or a verdict for this envelope's request,
    /// or `nil` once a terminal error occurs, attempts or time run out, or the task is cancelled.
    private static func send<C: Clock>(
        _ envelope: HookEnvelope,
        via transport: any HookTransport,
        policy: RetryPolicy,
        clock: C
    ) async -> HookReply? where C.Duration == Duration {
        // The retry window runs from when the connection was last lost: a request the host
        // received and then dropped (`noReply`, e.g. a host restart during a long wait for the
        // user) restarts it, so the request is re-sent however long the user took.
        var deadline = clock.now.advanced(by: policy.maxDuration)
        var attempt = 0
        var keepTrying = true
        while keepTrying {
            attempt += 1
            do {
                let reply = try await transport.send(envelope)
                guard reply.verdict == nil || reply.requestId == envelope.requestId else {
                    throw HookTransportError.mismatchedReply
                }
                return reply
            } catch {
                if case HookTransportError.noReply = error {
                    deadline = clock.now.advanced(by: policy.maxDuration)
                }
                guard !isTerminal(error), attempt < policy.maxAttempts, clock.now < deadline else { return nil }
                // A cancelled sleep ends the loop.
                keepTrying = (try? await clock.sleep(for: policy.delay)) != nil
            }
        }
        return nil
    }
}
