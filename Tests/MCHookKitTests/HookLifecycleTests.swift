import Foundation
import MCProtocol
import MCSocket
import Testing
@testable import MCHookKit

/// Records posted envelopes; `send` is never expected for these kinds.
private actor PostRecorder: HookTransport {
    private(set) var posted: [HookEnvelope] = []
    private(set) var sent = 0
    private let fails: Bool

    init(fails: Bool = false) {
        self.fails = fails
    }

    func send(_ envelope: HookEnvelope) async throws -> HookReply {
        sent += 1
        return HookReply(verdict: .allow, message: nil, requestId: envelope.requestId)
    }

    func post(_ envelope: HookEnvelope) async throws {
        posted.append(envelope)
        if fails { throw SocketError.invalidPath }
    }
}

private let env = ["MC_SESSION_ID": "s-1", "MC_HOOK_SOCKET": "/tmp/mc/hook.sock"]

private let lifecycleKinds: [HookKind] = [
    .sessionStart, .userPromptSubmit, .preToolUse, .postToolUse, .postToolUseFailure,
    .subagentStart, .subagentStop, .preCompact, .postCompact, .sessionEnd,
]

private func run(_ kind: String, _ stdin: Data, env: [String: String] = env, transport: PostRecorder) async -> HookOutput {
    await HookRunner.run(kind: kind, stdin: stdin, env: env, transport: transport, retryDelay: .zero)
}

private func json(_ value: JSONValue) -> Data {
    (try? LineCodec.encode(value)) ?? Data()
}

@Suite struct HookLifecycleTests {
    @Test(arguments: lifecycleKinds)
    func postsOnlyTheValidatedFields(_ kind: HookKind) async throws {
        let stdin = json(.object([
            "session_id": .string("abc"), "hook_event_name": .string("X"), "prompt": .string("secret prompt"),
            "tool_name": .string("Bash"), "tool_input": .object(["command": .string("rm -rf /")]),
            "tool_response": .string("lots"), "transcript_path": .string("/Users/me/.claude/projects/-p/a.jsonl"),
            "source": .string("startup"), "reason": .string("logout"),
        ]))
        let transport = PostRecorder()
        #expect(await run(kind.rawValue, stdin, transport: transport) == .noDecision)
        let posted = try #require(await transport.posted.first)
        #expect(posted.kind == kind)
        #expect(posted.sessionId == "s-1")
        #expect(posted.payload == .object([
            "tool_name": .string("Bash"), "transcript_path": .string("/Users/me/.claude/projects/-p/a.jsonl"),
            "source": .string("startup"), "reason": .string("logout"),
        ]))
        #expect(await transport.sent == 0)
    }

    /// The event itself still counts when its input cannot be read (a huge tool response,
    /// garbage, or nothing at all); only its fields are lost.
    @Test(arguments: [
        Data("not json".utf8), Data("[1]".utf8), Data(),
        Data("{\"tool_name\":\"Bash\",\"tool_response\":\"".utf8) + Data(count: LineCodec.maxLineBytes),
    ])
    func unreadableInputStillReportsTheEvent(_ stdin: Data) async throws {
        let transport = PostRecorder()
        #expect(await run("preToolUse", stdin, transport: transport) == .noDecision)
        #expect(await transport.posted.map(\.payload) == [.object([:])])
    }

    @Test func hostileFieldsAreDropped() async throws {
        let stdin = json(.object([
            "tool_name": .string("Bash; rm -rf ~"), "transcript_path": .string(String(repeating: "/a", count: 600)),
            "source": .string("\u{1B}[2J"), "reason": .number(4),
        ]))
        let transport = PostRecorder()
        _ = await run("sessionStart", stdin, transport: transport)
        #expect(await transport.posted.map(\.payload) == [.object([:])])
    }

    @Test func withoutTheEnvironmentNothingIsPosted() async {
        let transport = PostRecorder()
        #expect(await run("userPromptSubmit", Data("{}".utf8), env: [:], transport: transport) == .noDecision)
        #expect(await transport.posted.isEmpty)
    }

    @Test func postErrorsAreIgnored() async {
        let transport = PostRecorder(fails: true)
        #expect(await run("sessionEnd", Data("{}".utf8), transport: transport) == .noDecision)
        #expect(await transport.posted.count == 1)
    }
}

@Suite struct StatusLineHookTests {
    /// Claude Code's documented status line input, with extra keys the relay ignores.
    private static let sample = JSONValue.object([
        "hook_event_name": .string("Status"), "session_id": .string("abc"),
        "model": .object(["id": .string("claude-opus-5-5"), "display_name": .string("Opus 5.5")]),
        "workspace": .object(["current_dir": .string("/p")]),
        "cost": .object(["total_cost_usd": .number(1.2345), "total_duration_ms": .number(4000)]),
        "context_window": .object(["used_percentage": .number(42.4), "context_window_size": .number(1_000_000)]),
        "rate_limits": .object([
            "five_hour": .object(["used_percentage": .number(23.6), "resets_at": .number(1_800_003_600)]),
            "seven_day": .object(["used_percentage": .number(41), "resets_at": .string("2027-01-15T08:00:00Z")]),
        ]),
    ])

    @Test func relaysTheReportAndPrintsAShortLine() async throws {
        let transport = PostRecorder()
        let output = await run("statusline", json(Self.sample), transport: transport)
        #expect(output == HookOutput(stdout: Data("Opus 5.5 · ctx 42% · 5h 24% · 7d 41%\n".utf8), exitCode: 0))
        let posted = try #require(await transport.posted.first)
        #expect(posted.kind == .statusLine)
        #expect(StatusReport(payload: posted.payload) == StatusReport(
            model: "Opus 5.5", contextUsedPercent: 42.4, costUSD: 1.2345, fiveHourPercent: 23.6,
            fiveHourResetsAt: 1_800_003_600, sevenDayPercent: 41, sevenDayResetsAt: 1_800_000_000))
    }

    @Test func theModelIdStandsInForAMissingDisplayName() {
        let report = StatusLine.report(from: .object(["model": .object(["id": .string("claude-haiku-5-5")])]))
        #expect(report.model == "claude-haiku-5-5")
        #expect(StatusLine.line(for: report) == "claude-haiku-5-5")
    }

    @Test(arguments: [
        Data("garbage".utf8), Data(), Data("[]".utf8), Data("{}".utf8),
        Data("{\"model\":\"".utf8) + Data(repeating: UInt8(ascii: "a"), count: LineCodec.maxLineBytes),
    ])
    func unusableInputStillPrintsALine(_ stdin: Data) async throws {
        let transport = PostRecorder()
        let output = await run("statusline", stdin, transport: transport)
        #expect(output.stdout == Data("AI Mission Control\n".utf8))
        #expect(output.exitCode == 0)
        #expect(await transport.posted.map(\.payload) == [.object([:])])
    }

    /// Escape sequences in the model name never reach the terminal; absurd numbers vanish.
    @Test func hostileInputPrintsOnlyPlainText() async throws {
        let stdin = json(.object([
            "model": .object(["display_name": .string("\u{1B}]52;c;cGF5bG9hZA==\u{07}Opus\u{1B}[2J\n\r")]),
            "context_window": .object(["used_percentage": .number(-5)]),
            "rate_limits": .object(["five_hour": .object(["used_percentage": .number(1e300)]), "seven_day": .string("x")]),
        ]))
        let transport = PostRecorder()
        let output = await run("statusline", stdin, transport: transport)
        #expect(output.stdout == Data("Opus\n".utf8))
        #expect(await transport.posted.map(\.payload) == [.object(["model": .string("Opus")])])
    }

    @Test func printsALineWithoutTheEnvironmentOrTheHost() async {
        let alone = PostRecorder()
        let output = await run("statusline", json(Self.sample), env: [:], transport: alone)
        #expect(String(decoding: output.stdout, as: UTF8.self).hasPrefix("Opus 5.5"))
        #expect(await alone.posted.isEmpty)
        let down = PostRecorder(fails: true)
        #expect(await run("statusline", json(Self.sample), transport: down).stdout == output.stdout)
    }

    @Test func linesShowOnlyWhatIsKnown() {
        #expect(StatusLine.line(for: StatusReport(contextUsedPercent: 99.6)) == "ctx 100%")
        #expect(StatusLine.line(for: StatusReport(sevenDayPercent: 0.4)) == "7d 0%")
        #expect(StatusLine.line(for: StatusReport(costUSD: 3)) == StatusLine.fallback)
    }

    @Test func theCommandReadsStdinAndPrintsTheLine() async throws {
        let pipe = Pipe()
        try pipe.fileHandleForWriting.write(contentsOf: json(Self.sample))
        try pipe.fileHandleForWriting.close()
        let output = await HookRunner.runCommand(
            arguments: ["mc-hook", "statusline"], environment: [:], input: pipe.fileHandleForReading)
        #expect(String(decoding: output.stdout, as: UTF8.self) == "Opus 5.5 · ctx 42% · 5h 24% · 7d 41%\n")
    }
}
