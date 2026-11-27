import Foundation
import MCProtocol
import MCSocket
import Testing
@testable import MCHookKit

// MARK: - Fixtures

private struct TransportDown: Error {}

/// Replays a script of replies and failures, recording every envelope it is sent.
private actor ScriptedTransport: HookTransport {
    private var script: [Result<HookReply, any Error>]
    private(set) var sent: [HookEnvelope] = []

    init(_ script: [Result<HookReply, any Error>]) {
        self.script = script
    }

    func send(_ envelope: HookEnvelope) async throws -> HookReply {
        sent.append(envelope)
        guard !script.isEmpty else { throw TransportDown() }
        return try script.removeFirst().get()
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
        let transport = ScriptedTransport([.success(HookReply(verdict: .allow, message: nil))])
        #expect(await run(env: env, transport: transport) == .noDecision)
        #expect(await transport.sent.isEmpty)
    }

    @Test func acceptsASessionIdAtTheLengthCap() async {
        let env = ["MC_SESSION_ID": String(repeating: "s", count: 256), "MC_HOOK_SOCKET": "/s"]
        let transport = ScriptedTransport([.success(HookReply(verdict: .allow, message: nil))])
        #expect(await run(env: env, transport: transport).stdout == allowJSON)
    }

    @Test(arguments: ["", "PermissionRequest", "permission", "bogus"])
    func unknownKindGivesNoDecision(_ kind: String) async {
        let transport = ScriptedTransport([.success(HookReply(verdict: .allow, message: nil))])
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
        let transport = ScriptedTransport([.success(HookReply(verdict: .allow, message: nil))])
        #expect(await run(stdin: stdin, transport: transport) == .noDecision)
        #expect(await transport.sent.isEmpty)
    }

    @Test func oversizeStdinGivesNoDecision() async {
        let padding = String(repeating: " ", count: LineCodec.maxLineBytes)
        let stdin = Data("{\"a\":1}\(padding)".utf8)
        let transport = ScriptedTransport([.success(HookReply(verdict: .allow, message: nil))])
        #expect(await run(stdin: stdin, transport: transport) == .noDecision)
        #expect(await transport.sent.isEmpty)
    }
}

// MARK: - Permission requests

@Suite struct HookRunnerPermissionTests {
    @Test func allowReplyPrintsTheVerifiedAllowJSON() async throws {
        let transport = ScriptedTransport([.success(HookReply(verdict: .allow, message: "ignored"))])
        let output = await run(transport: transport)
        #expect(output == HookOutput(stdout: allowJSON, exitCode: 0))

        let sent = try #require(await transport.sent.first)
        #expect(sent.kind == .permissionRequest)
        #expect(sent.sessionId == "s-1")
        #expect(sent.payload["tool_name"] == .string("Bash"))
    }

    @Test func denyReplyPrintsTheVerifiedDenyJSON() async throws {
        let transport = ScriptedTransport([.success(HookReply(verdict: .deny, message: "Not on main"))])
        let output = await run(transport: transport)
        #expect(output.exitCode == 0)
        #expect(try LineCodec.decode(JSONValue.self, from: output.stdout) == denyJSON("Not on main"))
        #expect(output.stdout.last == UInt8(ascii: "\n"))
    }

    @Test func denyMessageIsSanitised() async throws {
        let hostile = "\u{1B}[31mrm\u{0}\n -rf\u{202E} /" + String(repeating: "x", count: 600)
        let transport = ScriptedTransport([.success(HookReply(verdict: .deny, message: hostile))])
        let output = await run(transport: transport)
        let expected = TextSanitizer.plain(hostile, maxLength: 500)
        #expect(expected.count == 500)
        #expect(!expected.contains("\u{1B}"))
        #expect(try LineCodec.decode(JSONValue.self, from: output.stdout) == denyJSON(expected))
    }

    @Test(arguments: [nil, "", "\u{1B}[0m \n\t"] as [String?])
    func denyWithoutAUsableMessageUsesTheDefault(_ message: String?) async throws {
        let transport = ScriptedTransport([.success(HookReply(verdict: .deny, message: message))])
        let output = await run(transport: transport)
        #expect(try LineCodec.decode(JSONValue.self, from: output.stdout)
            == denyJSON(HookOutput.defaultDenyMessage))
    }

    @Test func nilVerdictGivesNoDecision() async {
        let transport = ScriptedTransport([.success(HookReply(verdict: nil, message: "later"))])
        #expect(await run(transport: transport) == .noDecision)
    }

    /// Review Focus #1: a host that is briefly unreachable still gets the decision through.
    @Test func retriesConnectionErrorsWithTheSameRequestId() async throws {
        let transport = ScriptedTransport([
            .failure(TransportDown()), .failure(TransportDown()), .failure(TransportDown()),
            .success(HookReply(verdict: .allow, message: nil)),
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
        let first = ScriptedTransport([.success(HookReply(verdict: nil, message: nil))])
        let second = ScriptedTransport([.success(HookReply(verdict: nil, message: nil))])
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
    func sendsOnceAndIgnoresTheReply(_ kind: String) async throws {
        let transport = ScriptedTransport([.success(HookReply(verdict: .allow, message: nil))])
        #expect(await run(kind: kind, transport: transport) == .noDecision)
        let sent = await transport.sent
        #expect(sent.count == 1)
        #expect(sent.first?.kind.rawValue == kind)
    }

    @Test(arguments: ["notification", "stop", "stopFailure"])
    func sendsOnceAndIgnoresErrors(_ kind: String) async {
        let transport = ScriptedTransport([])
        #expect(await run(kind: kind, transport: transport) == .noDecision)
        #expect(await transport.sent.count == 1)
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

/// A host that answers every envelope with `reply`.
private func replying(_ reply: HookReply) -> @Sendable (LineConnection) async -> Void {
    { connection in
        guard let line = try? await connection.readLine(),
              (try? LineCodec.decode(HookEnvelope.self, from: line)) != nil,
              let data = try? LineCodec.encode(reply)
        else { return }
        try? await connection.write(data)
    }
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
        try await withHost(replying(HookReply(verdict: .deny, message: "no"))) { path in
            let reply = try await UnixSocketHookTransport(path: path).send(envelope)
            #expect(reply.verdict == .deny)
            #expect(reply.message == "no")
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
    }
}

@Suite struct HookCommandTests {
    @Test func relaysAPermissionRequestEndToEnd() async throws {
        try await withHost(replying(HookReply(verdict: .allow, message: nil))) { path in
            let output = await HookRunner.runCommand(
                arguments: ["mc-hook", "permissionRequest"],
                environment: ["MC_SESSION_ID": "s-1", "MC_HOOK_SOCKET": path],
                input: try stdinPipe(permissionStdin)
            )
            #expect(output == HookOutput(stdout: allowJSON, exitCode: 0))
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
