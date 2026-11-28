import Foundation
import MCProtocol
import MCSocket
import Synchronization
import Testing
@testable import MCHookKit

// MARK: - Fixtures

private struct TransportDown: Error {}

/// One scripted transport outcome.
private enum Step: Sendable {
    /// A reply carrying the envelope's own `requestId`, as a correct host sends.
    case reply(Verdict?, String?)
    /// A reply sent exactly as given (for wrong or missing request ids).
    case raw(HookReply)
    case fail(any Error & Sendable)
    /// Waits `after` on the transport's clock, then fails (a long-held connection that drops).
    case failAfter(Duration, any Error & Sendable)
}

/// Replays a script, recording every envelope it is sent or posted.
private actor ScriptedTransport: HookTransport {
    private var script: [Step]
    private(set) var sent: [HookEnvelope] = []
    private(set) var posted: [HookEnvelope] = []
    private let postError: (any Error & Sendable)?
    private let clock: TestClock?

    init(_ script: [Step], postError: (any Error & Sendable)? = nil, clock: TestClock? = nil) {
        self.script = script
        self.postError = postError
        self.clock = clock
    }

    func send(_ envelope: HookEnvelope) async throws -> HookReply {
        sent.append(envelope)
        guard !script.isEmpty else { throw TransportDown() }
        switch script.removeFirst() {
        case .reply(let verdict, let message):
            return HookReply(verdict: verdict, message: message, requestId: envelope.requestId)
        case .raw(let reply):
            return reply
        case .fail(let error):
            throw error
        case .failAfter(let wait, let error):
            try await clock?.sleep(for: wait)
            throw error
        }
    }

    func post(_ envelope: HookEnvelope) async throws {
        posted.append(envelope)
        if let postError { throw postError }
    }
}

/// A clock whose sleeps complete at once and advance its time by the slept amount.
private final class TestClock: Clock, Sendable {
    struct Instant: InstantProtocol {
        let offset: Duration
        func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Duration { other.offset - offset }
        static func < (lhs: Instant, rhs: Instant) -> Bool { lhs.offset < rhs.offset }
    }

    private let current = Mutex(Instant(offset: .zero))
    var now: Instant { current.withLock { $0 } }
    var minimumResolution: Duration { .zero }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        current.withLock { $0 = Swift.max($0, deadline) }
    }
}

private let permissionStdin = Data("""
    {"session_id":"24464519","prompt_id":"a736874e","hook_event_name":"PermissionRequest",\
    "tool_name":"Bash","tool_input":{"command":"touch spike-marker.txt"}}
    """.utf8)

private let env = ["MC_SESSION_ID": "s-1", "MC_HOOK_SOCKET": "/tmp/mc/hook.sock"]

private let allowJSON = Data(
    #"{"hookSpecificOutput":{"decision":{"behavior":"allow"},"hookEventName":"PermissionRequest"}}"#.utf8
) + Data("\n".utf8)

private func denyJSON(_ message: String) throws -> JSONValue {
    .object([
        "hookSpecificOutput": .object([
            "hookEventName": .string("PermissionRequest"),
            "decision": .object(["behavior": .string("deny"), "message": .string(message)]),
        ]),
    ])
}

private func run(
    kind: String = "permissionRequest",
    stdin: Data = permissionStdin,
    env: [String: String] = env,
    transport: ScriptedTransport,
    maxAttempts: Int = .max
) async -> HookOutput {
    await HookRunner.run(
        kind: kind, stdin: stdin, env: env, transport: transport,
        retryDelay: .zero, maxAttempts: maxAttempts
    )
}

// MARK: - Input validation

@Suite struct HookRunnerInputTests {
    private static let rejectedEnvironments: [[String: String]] = [
        [:],
        ["MC_HOOK_SOCKET": "/tmp/mc/hook.sock"],
        ["MC_SESSION_ID": "s-1"],
        ["MC_SESSION_ID": "", "MC_HOOK_SOCKET": "/tmp/mc/hook.sock"],
        ["MC_SESSION_ID": "s-1", "MC_HOOK_SOCKET": ""],
        ["MC_SESSION_ID": String(repeating: "s", count: 257), "MC_HOOK_SOCKET": "/tmp/mc/hook.sock"],
    ]

    @Test(arguments: rejectedEnvironments)
    func missingOrInvalidEnvironmentGivesNoDecision(_ env: [String: String]) async {
        let transport = ScriptedTransport([.reply(.allow, nil)])
        #expect(await run(env: env, transport: transport) == .noDecision)
        #expect(await transport.sent.isEmpty)
    }

    @Test func acceptsASessionIdAtTheLengthCap() async {
        let env = ["MC_SESSION_ID": String(repeating: "s", count: 256), "MC_HOOK_SOCKET": "/s"]
        let transport = ScriptedTransport([.reply(.allow, nil)])
        #expect(await run(env: env, transport: transport).stdout == allowJSON)
    }

    @Test(arguments: ["", "PermissionRequest", "permission", "bogus"])
    func unknownKindGivesNoDecision(_ kind: String) async {
        let transport = ScriptedTransport([.reply(.allow, nil)])
        #expect(await run(kind: kind, transport: transport) == .noDecision)
        #expect(await transport.sent.isEmpty)
    }

    @Test(arguments: [
        Data("not json".utf8),
        Data("[1,2]".utf8),
        Data("\"text\"".utf8),
        Data(),
        Data([0xEF, 0xBB, 0xBF]) + Data("{}".utf8),
        Data("{\"a\":\"\u{0}\"}".utf8),
    ])
    func invalidStdinGivesNoDecision(_ stdin: Data) async {
        let transport = ScriptedTransport([.reply(.allow, nil)])
        #expect(await run(stdin: stdin, transport: transport) == .noDecision)
        #expect(await transport.sent.isEmpty)
    }

    @Test func oversizeStdinGivesNoDecision() async {
        let padding = String(repeating: " ", count: LineCodec.maxLineBytes)
        let stdin = Data("{\"a\":1}\(padding)".utf8)
        let transport = ScriptedTransport([.reply(.allow, nil)])
        #expect(await run(stdin: stdin, transport: transport) == .noDecision)
        #expect(await transport.sent.isEmpty)
    }
}

// MARK: - Permission requests

@Suite struct HookRunnerPermissionTests {
    @Test func allowReplyPrintsTheVerifiedAllowJSON() async throws {
        let transport = ScriptedTransport([.reply(.allow, "ignored")])
        let output = await run(transport: transport)
        #expect(output == HookOutput(stdout: allowJSON, exitCode: 0))

        let sent = try #require(await transport.sent.first)
        #expect(sent.kind == .permissionRequest)
        #expect(sent.sessionId == "s-1")
        #expect(sent.payload["tool_name"] == .string("Bash"))
    }

    @Test func denyReplyPrintsTheVerifiedDenyJSON() async throws {
        let transport = ScriptedTransport([.reply(.deny, "Not on main")])
        let output = await run(transport: transport)
        #expect(output.exitCode == 0)
        #expect(try LineCodec.decode(JSONValue.self, from: output.stdout) == denyJSON("Not on main"))
        #expect(output.stdout.last == UInt8(ascii: "\n"))
    }

    @Test func denyMessageIsSanitised() async throws {
        let hostile = "\u{1B}[31mrm\u{0}\n -rf\u{202E} /" + String(repeating: "x", count: 600)
        let transport = ScriptedTransport([.reply(.deny, hostile)])
        let output = await run(transport: transport)
        let expected = TextSanitizer.plain(hostile, maxLength: 500)
        #expect(expected.count == 500)
        #expect(!expected.contains("\u{1B}"))
        #expect(try LineCodec.decode(JSONValue.self, from: output.stdout) == denyJSON(expected))
    }

    @Test(arguments: [nil, "", "\u{1B}[0m \n\t"] as [String?])
    func denyWithoutAUsableMessageUsesTheDefault(_ message: String?) async throws {
        let transport = ScriptedTransport([.reply(.deny, message)])
        let output = await run(transport: transport)
        #expect(try LineCodec.decode(JSONValue.self, from: output.stdout)
            == denyJSON(HookOutput.defaultDenyMessage))
    }

    @Test func nilVerdictGivesNoDecision() async {
        let transport = ScriptedTransport([.reply(nil, "later")])
        #expect(await run(transport: transport) == .noDecision)
        #expect(await transport.sent.count == 1)
    }

    @Test func nilVerdictWithAForeignRequestIdGivesNoDecisionWithoutRetry() async {
        let transport = ScriptedTransport([.raw(HookReply(verdict: nil, message: nil, requestId: UUID()))])
        #expect(await run(transport: transport) == .noDecision)
        #expect(await transport.sent.count == 1)
    }

    /// M1: a verdict is only trusted when it names this invocation's request.
    @Test(arguments: [UUID(), nil] as [UUID?])
    func verdictForAnotherRequestIsRetried(_ foreign: UUID?) async throws {
        let transport = ScriptedTransport([
            .raw(HookReply(verdict: .allow, message: nil, requestId: foreign)),
            .reply(.deny, "mine"),
        ])
        let output = await run(transport: transport)
        #expect(try LineCodec.decode(JSONValue.self, from: output.stdout) == denyJSON("mine"))
        #expect(await transport.sent.count == 2)
    }

    @Test func verdictForAnotherRequestNeverDecides() async {
        let transport = ScriptedTransport([
            .raw(HookReply(verdict: .allow, message: nil, requestId: UUID())),
            .raw(HookReply(verdict: .allow, message: nil, requestId: nil)),
        ])
        #expect(await run(transport: transport, maxAttempts: 2) == .noDecision)
    }

    /// Review Focus #1: a host that is briefly unreachable still gets the decision through.
    @Test func retriesConnectionErrorsWithTheSameRequestId() async throws {
        let transport = ScriptedTransport([
            .fail(TransportDown()), .fail(TransportDown()), .fail(TransportDown()),
            .reply(.allow, nil),
        ])
        let output = await run(transport: transport)
        #expect(output.stdout == allowJSON)

        let sent = await transport.sent
        #expect(sent.count == 4)
        #expect(Set(sent.map(\.requestId)).count == 1)
    }

    @Test func exhaustedAttemptsGiveNoDecision() async {
        let transport = ScriptedTransport([])
        #expect(await run(transport: transport, maxAttempts: 3) == .noDecision)
        #expect(await transport.sent.count == 3)
    }

    @Test(arguments: [0, -5])
    func nonPositiveMaxAttemptsStillTriesOnce(_ maxAttempts: Int) async {
        let transport = ScriptedTransport([])
        #expect(await run(transport: transport, maxAttempts: maxAttempts) == .noDecision)
        #expect(await transport.sent.count == 1)
    }

    /// I4: errors that a retry cannot fix end the hook at once.
    @Test(arguments: [
        SocketError.invalidPath, SocketError.pathTooLong(maxBytes: 103), SocketError.peerRejected,
        LineCodecError.tooLarge,
    ] as [any Error & Sendable])
    func terminalErrorsAreNotRetried(_ error: any Error & Sendable) async {
        let transport = ScriptedTransport([.fail(error), .reply(.allow, nil)])
        #expect(await run(transport: transport) == .noDecision)
        #expect(await transport.sent.count == 1)
    }

    @Test(arguments: [
        SocketError.system(call: "connect", code: ECONNREFUSED), SocketError.timedOut,
        SocketError.closed, HookTransportError.noReply, LineCodecError.invalidEncoding,
    ] as [any Error & Sendable])
    func transientErrorsAreRetried(_ error: any Error & Sendable) async {
        let transport = ScriptedTransport([.fail(error), .reply(.allow, nil)])
        #expect(await run(transport: transport).stdout == allowJSON)
        #expect(await transport.sent.count == 2)
    }

    /// M5: retrying stops once the total retry window has passed.
    @Test func retryingStopsAfterTheRetryWindow() async {
        #expect(HookRunner.defaultMaxRetryDuration == .seconds(600))
        let transport = ScriptedTransport([])
        let output = await HookRunner.run(
            kind: "permissionRequest", stdin: permissionStdin, env: env, transport: transport,
            retryDelay: .seconds(2), maxAttempts: .max,
            maxRetryDuration: .seconds(600), clock: TestClock()
        )
        #expect(output == .noDecision)
        // Sends at t = 0, 2, …, 600 seconds.
        #expect(await transport.sent.count == 301)
    }

    /// R5: a host restart after a long wait for the user is still retried, because the retry
    /// window runs from when the connection was lost, not from when the hook started.
    @Test func retryWindowRestartsAfterADeliveredRequestIsLost() async {
        let clock = TestClock()
        let script: [Step] = [.failAfter(.seconds(3600), HookTransportError.noReply)]
            + Array(repeating: .fail(TransportDown()), count: 100) + [.reply(.allow, nil)]
        let transport = ScriptedTransport(script, clock: clock)
        let output = await HookRunner.run(
            kind: "permissionRequest", stdin: permissionStdin, env: env, transport: transport,
            retryDelay: .seconds(2), maxAttempts: .max,
            maxRetryDuration: .seconds(600), clock: clock
        )
        #expect(output.stdout == allowJSON)
        #expect(await transport.sent.count == 102)
    }

    /// A connection that never delivered does not restart the window, however long it took.
    @Test func undeliveredFailuresDoNotRestartTheRetryWindow() async {
        let clock = TestClock()
        let transport = ScriptedTransport(
            [.failAfter(.seconds(3600), TransportDown()), .reply(.allow, nil)], clock: clock)
        let output = await HookRunner.run(
            kind: "permissionRequest", stdin: permissionStdin, env: env, transport: transport,
            retryDelay: .seconds(2), maxAttempts: .max,
            maxRetryDuration: .seconds(600), clock: clock
        )
        #expect(output == .noDecision)
        #expect(await transport.sent.count == 1)
    }

    @Test func cancellationStopsRetryingWithNoDecision() async {
        let transport = ScriptedTransport([])
        let task = Task {
            await HookRunner.run(
                kind: "permissionRequest", stdin: permissionStdin, env: env,
                transport: transport, retryDelay: .seconds(3600)
            )
        }
        task.cancel()
        #expect(await task.value == .noDecision)
        #expect(await transport.sent.count == 1)
    }

    @Test func eachInvocationGetsItsOwnRequestId() async throws {
        let first = ScriptedTransport([.reply(nil, nil)])
        let second = ScriptedTransport([.reply(nil, nil)])
        _ = await run(transport: first)
        _ = await run(transport: second)
        let a = try #require(await first.sent.first)
        let b = try #require(await second.sent.first)
        #expect(a.requestId != b.requestId)
    }
}

// MARK: - Fire-and-forget kinds

@Suite struct HookRunnerEventTests {
    @Test(arguments: ["notification", "stop", "stopFailure"])
    func postsOnceWithoutWaitingForAReply(_ kind: String) async throws {
        let transport = ScriptedTransport([.reply(.allow, nil)])
        #expect(await run(kind: kind, transport: transport) == .noDecision)
        let posted = await transport.posted
        #expect(posted.count == 1)
        #expect(posted.first?.kind.rawValue == kind)
        #expect(await transport.sent.isEmpty)
    }

    @Test(arguments: ["notification", "stop", "stopFailure"])
    func ignoresPostErrors(_ kind: String) async {
        let transport = ScriptedTransport([], postError: TransportDown())
        #expect(await run(kind: kind, transport: transport) == .noDecision)
        #expect(await transport.posted.count == 1)
    }
}

// MARK: - Output encoding

@Suite struct HookOutputTests {
    @Test func noDecisionIsEmptyWithExitZero() {
        #expect(HookOutput.noDecision == HookOutput(stdout: Data(), exitCode: 0))
    }

    @Test func unencodableValuesBecomeNoOutput() {
        #expect(HookOutput.encoded(JSONValue.number(.nan)) == Data())
    }
}

// MARK: - Real transport and command entry point

private func freshSocketPath() -> String {
    NSTemporaryDirectory() + "mc-" + UUID().uuidString.prefix(8) + "/h.sock"
}

private func withHost(
    _ respond: @escaping @Sendable (LineConnection) async -> Void,
    _ body: (String) async throws -> Void
) async throws {
    let path = freshSocketPath()
    let server = try UnixSocketServer(path: path, handler: respond)
    try server.start()
    defer {
        server.stop()
        try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent)
    }
    try await body(path)
}

/// A host that answers every envelope with `verdict`, naming the envelope's request.
private func replying(_ verdict: Verdict?, _ message: String? = nil) -> @Sendable (LineConnection) async -> Void {
    { connection in
        guard let line = try? await connection.readLine(),
              let envelope = try? LineCodec.decode(HookEnvelope.self, from: line),
              let data = try? LineCodec.encode(
                  HookReply(verdict: verdict, message: message, requestId: envelope.requestId))
        else { return }
        try? await connection.write(data)
    }
}

/// Counts connections and records the envelopes a host received.
private actor HostLog {
    private(set) var envelopes: [HookEnvelope] = []
    private(set) var connections = 0

    func connected() { connections += 1 }
    func received(_ envelope: HookEnvelope) { envelopes.append(envelope) }
}

private func stdinPipe(_ data: Data) throws -> FileHandle {
    let pipe = Pipe()
    try pipe.fileHandleForWriting.write(contentsOf: data)
    try pipe.fileHandleForWriting.close()
    return pipe.fileHandleForReading
}

@Suite struct UnixSocketHookTransportTests {
    private let envelope = HookEnvelope(
        kind: .permissionRequest, sessionId: "s-1", requestId: UUID(), payload: .object([:]))

    @Test func returnsTheHostReply() async throws {
        try await withHost(replying(.deny, "no")) { path in
            let reply = try await UnixSocketHookTransport(path: path).send(envelope)
            #expect(reply.verdict == .deny)
            #expect(reply.message == "no")
            #expect(reply.requestId == envelope.requestId)
        }
    }

    @Test func throwsWhenTheHostClosesWithoutReplying() async throws {
        try await withHost({ connection in _ = try? await connection.readLine() }) { path in
            await #expect(throws: HookTransportError.noReply) {
                try await UnixSocketHookTransport(path: path).send(envelope)
            }
        }
    }

    @Test func throwsOnAMalformedReply() async throws {
        let garbage: @Sendable (LineConnection) async -> Void = { connection in
            _ = try? await connection.readLine()
            try? await connection.write(Data("{\"verdict\":\"maybe\"}\n".utf8))
        }
        try await withHost(garbage) { path in
            await #expect(throws: DecodingError.self) {
                try await UnixSocketHookTransport(path: path).send(envelope)
            }
        }
    }

    @Test func throwsWithoutAHost() async {
        await #expect(throws: SocketError.self) {
            try await UnixSocketHookTransport(path: freshSocketPath()).send(envelope)
        }
        await #expect(throws: SocketError.self) {
            try await UnixSocketHookTransport(path: freshSocketPath()).post(envelope)
        }
    }

    /// F3: post half-closes and waits until the host has read the envelope and closed, so
    /// mc-hook never exits (and drops the line) before the host saw it.
    @Test func postWaitsUntilTheHostClosed() async throws {
        let log = HostLog()
        let slow: @Sendable (LineConnection) async -> Void = { connection in
            guard let line = try? await connection.readLine(),
                  let envelope = try? LineCodec.decode(HookEnvelope.self, from: line) else { return }
            // The client's half-close is seen as end of stream after the line.
            let next = try? await connection.readLine()
            #expect(next == .some(nil))
            try? await Task.sleep(for: .milliseconds(300))
            await log.received(envelope)
        }
        try await withHost(slow) { path in
            let started = ContinuousClock.now
            try await UnixSocketHookTransport(path: path).post(envelope)
            #expect(ContinuousClock.now - started >= .milliseconds(300))
            #expect(await log.envelopes.first?.requestId == envelope.requestId)
        }
    }

    @Test func postGivesUpOnAHostThatNeverCloses() async throws {
        let log = HostLog()
        let silent: @Sendable (LineConnection) async -> Void = { connection in
            if let line = try? await connection.readLine(),
               let envelope = try? LineCodec.decode(HookEnvelope.self, from: line) {
                await log.received(envelope)
            }
            // Never replies; holds the connection open.
            try? await Task.sleep(for: .seconds(10))
        }
        try await withHost(silent) { path in
            let started = ContinuousClock.now
            try await UnixSocketHookTransport(path: path, closeTimeout: .milliseconds(200)).post(envelope)
            let elapsed = ContinuousClock.now - started
            #expect(elapsed >= .milliseconds(200) && elapsed < .seconds(2))
            #expect(await log.envelopes.first?.requestId == envelope.requestId)
        }
    }

    @Test func closeTimeoutIsTwoSeconds() {
        #expect(UnixSocketHookTransport.defaultCloseTimeout == .seconds(2))
    }

    @Test func sendTimeoutIsTwoSeconds() {
        #expect(UnixSocketHookTransport.sendTimeout == .seconds(2))
    }
}

@Suite struct HookCommandTests {
    @Test func relaysAPermissionRequestEndToEnd() async throws {
        try await withHost(replying(.allow)) { path in
            let output = await HookRunner.runCommand(
                arguments: ["mc-hook", "permissionRequest"],
                environment: ["MC_SESSION_ID": "s-1", "MC_HOOK_SOCKET": path],
                input: try stdinPipe(permissionStdin)
            )
            #expect(output == HookOutput(stdout: allowJSON, exitCode: 0))
        }
    }

    /// I1: a hung host cannot stall Claude's Stop or Notification hooks.
    @Test(arguments: ["stop", "notification", "stopFailure"])
    func fireAndForgetReturnsPromptlyFromAHostThatNeverReplies(_ kind: String) async throws {
        let hung: @Sendable (LineConnection) async -> Void = { connection in
            _ = try? await connection.readLine()
            try? await Task.sleep(for: .seconds(10))
        }
        try await withHost(hung) { path in
            let started = ContinuousClock.now
            let output = await HookRunner.runCommand(
                arguments: ["mc-hook", kind],
                environment: ["MC_SESSION_ID": "s-1", "MC_HOOK_SOCKET": path],
                input: try stdinPipe(permissionStdin)
            )
            #expect(output == .noDecision)
            #expect(ContinuousClock.now - started < .seconds(3))
        }
    }

    /// M7: an unterminated reply followed by close is no reply, retried, never a decision.
    @Test func partialReplyLineIsRetriedAndNeverDecides() async throws {
        let log = HostLog()
        let partial: @Sendable (LineConnection) async -> Void = { connection in
            await log.connected()
            guard let line = try? await connection.readLine(),
                  let envelope = try? LineCodec.decode(HookEnvelope.self, from: line)
            else { return }
            let reply = try? LineCodec.encode(HookReply(verdict: .allow, message: nil, requestId: envelope.requestId))
            try? await connection.write(Data((reply ?? Data()).dropLast()))
        }
        try await withHost(partial) { path in
            let output = await HookRunner.run(
                kind: "permissionRequest", stdin: permissionStdin,
                env: ["MC_SESSION_ID": "s-1", "MC_HOOK_SOCKET": path],
                transport: UnixSocketHookTransport(path: path),
                retryDelay: .zero, maxAttempts: 3
            )
            #expect(output == .noDecision)
            #expect(await log.connections == 3)
        }
    }

    @Test func missingKindArgumentGivesNoDecision() async throws {
        let output = await HookRunner.runCommand(
            arguments: ["mc-hook"], environment: env, input: try stdinPipe(permissionStdin))
        #expect(output == .noDecision)
    }

    @Test func missingSocketVariableGivesNoDecision() async throws {
        let output = await HookRunner.runCommand(
            arguments: ["mc-hook", "permissionRequest"],
            environment: ["MC_SESSION_ID": "s-1"],
            input: try stdinPipe(permissionStdin)
        )
        #expect(output == .noDecision)
    }

    @Test func readInputIsCappedJustAboveTheLineLimit() throws {
        let big = Data(count: LineCodec.maxLineBytes + 10)
        let pipe = Pipe()
        let writer = Thread { try? pipe.fileHandleForWriting.write(contentsOf: big); try? pipe.fileHandleForWriting.close() }
        writer.start()
        let read = HookRunner.readInput(from: pipe.fileHandleForReading)
        #expect(read.count == LineCodec.maxLineBytes + 1)
        try pipe.fileHandleForReading.close()
    }

    @Test func readInputOfAnEmptyOrBrokenStreamIsEmpty() throws {
        #expect(HookRunner.readInput(from: try stdinPipe(Data())) == Data())
        let closed = try stdinPipe(Data("x".utf8))
        try closed.close()
        #expect(HookRunner.readInput(from: closed) == Data())
    }
}
