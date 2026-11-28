import Foundation
import MCProtocol
import MCSocket
import Testing
@testable import MCHookKit

/// Answers every `send` with `verdict` (naming the envelope's request) and records what it got.
private actor RecordingTransport: HookTransport {
    private(set) var sent: [HookEnvelope] = []
    private(set) var posted: [HookEnvelope] = []
    private let verdict: Verdict?
    private let message: String?

    init(_ verdict: Verdict? = nil, message: String? = nil) {
        self.verdict = verdict
        self.message = message
    }

    func send(_ envelope: HookEnvelope) async throws -> HookReply {
        sent.append(envelope)
        return HookReply(verdict: verdict, message: message, requestId: envelope.requestId)
    }

    func post(_ envelope: HookEnvelope) async throws {
        posted.append(envelope)
    }
}

private let env = ["MC_SESSION_ID": "mc-1", "MC_HOOK_SOCKET": "/tmp/h.sock"]
private let rollout = "/Users/tester/.codex/sessions/2026/11/28/rollout-2026-11-28T11-55-13-0199a1b2-0000-7000-8000-000000000001.jsonl"
private let codexId = "0199A1B2-0000-7000-8000-000000000001"

/// The verified Codex 0.172 PermissionRequest payload (research codex.md §2).
private let permissionStdin = Data("""
    {"session_id":"\(codexId)","turn_id":"0199a1b2-turn","transcript_path":"\(rollout)",\
    "cwd":"/private/var/folders/x/tmp.X","hook_event_name":"PermissionRequest","model":"gpt-6.2-astra",\
    "permission_mode":"default","tool_name":"Bash",\
    "tool_input":{"command":"touch mc-second.txt","description":"Allow creating mc-second.txt?"}}
    """.utf8)

private func run(
    _ event: String, _ stdin: Data, transport: RecordingTransport, environment: [String: String] = env
) async -> HookOutput {
    await CodexHookRunner.run(
        event: event, stdin: stdin, env: environment, transport: transport, maxAttempts: 1)
}

private func json(_ object: [String: JSONValue]) throws -> Data {
    try LineCodec.encode(JSONValue.object(object))
}

private func decision(_ output: HookOutput) throws -> JSONValue? {
    try LineCodec.decode(JSONValue.self, from: output.stdout)["hookSpecificOutput"]?["decision"]
}

@Suite struct CodexHookRunnerTests {
    @Test func aPermissionRequestIsRelayedAndAllowed() async throws {
        let transport = RecordingTransport(.allow)
        let output = await run("PermissionRequest", permissionStdin, transport: transport)
        #expect(output.exitCode == 0)
        #expect(String(decoding: output.stdout, as: UTF8.self)
            == #"{"hookSpecificOutput":{"decision":{"behavior":"allow"},"hookEventName":"PermissionRequest"}}"# + "\n")
        let envelope = try #require(await transport.sent.first)
        #expect(envelope.kind == .permissionRequest)
        #expect(envelope.sessionId == "mc-1")
        // Only the checked fields reach the host.
        #expect(envelope.payload == .object([
            "hook_event_name": .string("PermissionRequest"),
            "agent": .string("codex"),
            "turn_id": .string("0199a1b2-turn"),
            "tool_name": .string("Bash"),
            "tool_input": .object([
                "command": .string("touch mc-second.txt"), "description": .string("Allow creating mc-second.txt?"),
            ]),
            "cwd": .string("/private/var/folders/x/tmp.X"),
        ]))
    }

    @Test func aDenyCarriesItsMessageInTheJSONCodexReads() async throws {
        let output = await run("PermissionRequest", permissionStdin, transport: RecordingTransport(.deny, message: "Not on main"))
        #expect(try decision(output) == .object(["behavior": .string("deny"), "message": .string("Not on main")]))
        let escaped = await run("PermissionRequest", permissionStdin, transport: RecordingTransport(.deny, message: "x\u{1B}[31m"))
        #expect(try decision(escaped)?["message"]?.stringValue?.contains("\u{1B}") == false)
        let blank = await run("PermissionRequest", permissionStdin, transport: RecordingTransport(.deny))
        #expect(try decision(blank) == .object(["behavior": .string("deny"), "message": .string(HookOutput.defaultDenyMessage)]))
    }

    @Test func noVerdictMeansCodexAsksInItsOwnPrompt() async throws {
        #expect(await run("PermissionRequest", permissionStdin, transport: RecordingTransport()) == .noDecision)
    }

    @Test func lifecycleEventsArePostedWithoutWaiting() async throws {
        let transport = RecordingTransport(.allow)
        let pre = try json([
            "hook_event_name": .string("PreToolUse"), "tool_name": .string("apply_patch"),
            "tool_use_id": .string("call_1"), "tool_input": .object(["patch": .string("*** Begin Patch")]),
            "cwd": .string("relative/dir"),
        ])
        let stop = try json(["hook_event_name": .string("Stop"), "turn_id": .string("t"), "last_assistant_message": .string("done")])
        #expect(await run("PreToolUse", pre, transport: transport) == .noDecision)
        #expect(await run("Stop", stop, transport: transport) == .noDecision)
        let posted = await transport.posted
        #expect(posted.map(\.kind) == [.preToolUse, .stop])
        #expect(posted[0].payload["tool_use_id"] == .string("call_1"))
        #expect(posted[0].payload["cwd"] == nil)
        #expect(posted[1].payload == .object([
            "hook_event_name": .string("Stop"), "agent": .string("codex"), "turn_id": .string("t"),
        ]))
        #expect(await transport.sent.isEmpty)
    }

    /// mc-hook only bounds `transcript_path`: whether it is a rollout is the host's to say.
    @Test func sessionStartReportsTheCodexIdAndABoundedTranscript() async throws {
        let transport = RecordingTransport()
        let start = try json([
            "hook_event_name": .string("SessionStart"), "session_id": .string(codexId),
            "transcript_path": .string(rollout), "source": .string("startup"), "model": .string("m"),
        ])
        #expect(await run("SessionStart", start, transport: transport) == .noDecision)
        let hostile = try json([
            "session_id": .string(codexId), "transcript_path": .string("/Users/tester/.codex/rollout\n.jsonl"),
            "source": .string(String(repeating: "s", count: 33)),
        ])
        #expect(await run("SessionStart", hostile, transport: transport) == .noDecision)
        let oversize = try json([
            "session_id": .string(codexId),
            "transcript_path": .string("/" + String(repeating: "a", count: HookFields.maxPathBytes)),
        ])
        #expect(await run("SessionStart", oversize, transport: transport) == .noDecision)
        let elsewhere = try json(["session_id": .string(codexId), "transcript_path": .string("/Users/tester/.codex/auth.json")])
        #expect(await run("SessionStart", elsewhere, transport: transport) == .noDecision)
        let posted = await transport.posted
        #expect(posted.map(\.kind) == [.sessionStart, .sessionStart, .sessionStart, .sessionStart])
        #expect(posted[2].payload["transcript_path"] == nil)
        // Relayed as it came: the host refuses what is not a rollout of its user.
        #expect(posted[3].payload["transcript_path"] == .string("/Users/tester/.codex/auth.json"))
        #expect(posted[0].payload == .object([
            "hook_event_name": .string("SessionStart"), "agent": .string("codex"),
            "session_id": .string(codexId.lowercased()), "transcript_path": .string(rollout), "source": .string("startup"),
        ]))
        #expect(posted[1].payload["transcript_path"] == nil)
        #expect(posted[1].payload["source"] == nil)
    }

    @Test(arguments: [
        ("SessionStart", #"{"transcript_path":"/x"}"#),
        ("SessionStart", #"{"session_id":"not-a-uuid"}"#),
        ("SessionStart", #"{"session_id":7}"#),
        ("PermissionRequest", #"{"tool_input":{}}"#),
        ("PermissionRequest", #"{"tool_name":""}"#),
        ("PermissionRequest", #"{"tool_name":"Ba\u0007sh"}"#),
        ("PermissionRequest", #"{"tool_name":["Bash"]}"#),
        ("PermissionRequest", #"{"hook_event_name":"Stop","tool_name":"Bash"}"#),
        ("PermissionRequest", #"["tool_name","Bash"]"#),
        ("PermissionRequest", #""Bash""#),
        ("PermissionRequest", "not json"),
        ("PermissionRequest", ""),
        ("Notification", #"{"tool_name":"Bash"}"#),
        ("", #"{"tool_name":"Bash"}"#),
        ("permissionRequest", #"{"tool_name":"Bash"}"#),
    ])
    func malformedOrHostileInputNeverDecides(_ event: String, _ stdin: String) async throws {
        let transport = RecordingTransport(.allow)
        #expect(await run(event, Data(stdin.utf8), transport: transport) == .noDecision)
        #expect(await transport.sent.isEmpty)
        #expect(await transport.posted.isEmpty)
    }

    @Test func oversizeLongOrDeepInputNeverDecides() async throws {
        let transport = RecordingTransport(.allow)
        let huge = Data(#"{"tool_name":"Bash","tool_input":{"command":""#.utf8)
            + Data(repeating: UInt8(ascii: "a"), count: LineCodec.maxLineBytes) + Data(#""}}"#.utf8)
        #expect(await run("PermissionRequest", huge, transport: transport) == .noDecision)
        // Fits the cap, but not once the checked fields are added.
        let edge = try LineCodec.encode(JSONValue.object([
            "tool_name": .string("Bash"),
            "tool_input": .string(String(repeating: "a", count: LineCodec.maxLineBytes - 64)),
        ]))
        #expect(edge.count <= LineCodec.maxLineBytes)
        #expect(await run("PermissionRequest", edge, transport: transport) == .noDecision)
        let longName = try json(["tool_name": .string(String(repeating: "B", count: 257))])
        #expect(await run("PermissionRequest", longName, transport: transport) == .noDecision)
        let deep = Data((String(repeating: "[", count: 10_000) + String(repeating: "]", count: 10_000)).utf8)
        #expect(await run("PermissionRequest", Data(#"{"tool_name":"Bash","tool_input":"#.utf8) + deep + Data("}".utf8),
                          transport: transport) == .noDecision)
        #expect(await transport.sent.isEmpty)
    }

    @Test func aMissingSessionOrSocketNeverDecides() async throws {
        let transport = RecordingTransport(.allow)
        #expect(await run("PermissionRequest", permissionStdin, transport: transport, environment: [:]) == .noDecision)
        #expect(await run("PermissionRequest", permissionStdin, transport: transport,
                          environment: ["MC_SESSION_ID": "mc-1"]) == .noDecision)
        #expect(await transport.sent.isEmpty)
    }

    @Test func theEventNamesAreCodexs() {
        #expect(CodexHookEvent.allCases.map(\.rawValue) == ["PermissionRequest", "PreToolUse", "Stop", "SessionStart"])
    }

    /// `mc-hook codex <Event>` reaches the Codex runner; an unreachable socket is no decision.
    @Test func theCommandLineSelectsCodexMode() async throws {
        let pipe = Pipe()
        try pipe.fileHandleForWriting.write(contentsOf: permissionStdin)
        try pipe.fileHandleForWriting.close()
        let started = ContinuousClock.now
        let output = await HookRunner.runCommand(
            arguments: ["mc-hook", "codex", "PermissionRequest"],
            environment: ["MC_SESSION_ID": "mc-1", "MC_HOOK_SOCKET": "relative.sock"],
            input: pipe.fileHandleForReading
        )
        #expect(output == .noDecision)
        // A relative socket path is a terminal error: no retries.
        #expect(ContinuousClock.now - started < .seconds(2))

        let empty = Pipe()
        try empty.fileHandleForWriting.close()
        #expect(await CodexHookRunner.runCommand(
            arguments: ["mc-hook", "codex"], environment: env, input: empty.fileHandleForReading) == .noDecision)

        // No socket variable: nothing to send to.
        let noSocket = Pipe()
        try noSocket.fileHandleForWriting.write(contentsOf: Data(#"{"tool_name":"Bash"}"#.utf8))
        try noSocket.fileHandleForWriting.close()
        #expect(await CodexHookRunner.runCommand(
            arguments: ["mc-hook", "codex", "PreToolUse"], environment: ["MC_SESSION_ID": "mc-1"],
            input: noSocket.fileHandleForReading) == .noDecision)
    }

    @Test func aRequestWithoutToolInputStillReachesTheHost() async throws {
        let transport = RecordingTransport()
        _ = await run("PermissionRequest", Data(#"{"tool_name":"Bash"}"#.utf8), transport: transport)
        #expect(await transport.sent.first?.payload["tool_input"] == .null)
    }
}
