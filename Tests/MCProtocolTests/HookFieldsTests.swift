import Foundation
import Testing
@testable import MCProtocol

/// The fields read from Claude Code's hook and status line input are validated the same
/// way by `mc-hook` and the host.
@Suite struct HookFieldsTests {
    @Test(arguments: ["Bash", "mcp__github__create_issue", "Task.v2", "a:b-c", String(repeating: "x", count: 128)])
    func acceptsToolNames(_ name: String) {
        #expect(HookFields.toolName(.string(name)) == name)
    }

    @Test(arguments: [
        JSONValue.string(""), .string("Bash Tool"), .string("rm;ls"), .string("Bäsh"), .string("a\u{1B}[0m"),
        .string(String(repeating: "x", count: 129)), .number(1), .null,
    ])
    func rejectsToolNames(_ value: JSONValue) {
        #expect(HookFields.toolName(value) == nil)
    }

    @Test func rejectsAMissingToolName() {
        #expect(HookFields.toolName(nil) == nil)
    }

    @Test(arguments: ["startup", "prompt_input_exit", String(repeating: "a", count: 32)])
    func acceptsTokens(_ token: String) {
        #expect(HookFields.token(.string(token)) == token)
    }

    @Test(arguments: [
        JSONValue.string(""), .string("Startup"), .string("start-up"), .string("x y"),
        .string(String(repeating: "a", count: 33)), .bool(true),
    ])
    func rejectsTokens(_ value: JSONValue) {
        #expect(HookFields.token(value) == nil)
    }

    @Test func boundsPaths() {
        #expect(HookFields.boundedPath(.string("/a/b.jsonl")) == "/a/b.jsonl")
        #expect(HookFields.boundedPath(.string(String(repeating: "a", count: 1024))) != nil)
        #expect(HookFields.boundedPath(.string(String(repeating: "a", count: 1025))) == nil)
        #expect(HookFields.boundedPath(.string("")) == nil)
        #expect(HookFields.boundedPath(.string("/a\n/b")) == nil)
        #expect(HookFields.boundedPath(.string("/a\u{85}b")) == nil)
        #expect(HookFields.boundedPath(.string("/a\u{7F}b")) == nil)
        #expect(HookFields.boundedPath(.number(3)) == nil)
    }

    @Test(arguments: ["/Users/me", "/Users/me/"])
    func acceptsMainTranscripts(_ home: String) {
        let path = "/Users/me/.claude/projects/-Users-me-code-demo/0f8e2c1a-6b1d-4c4e-9a37-5d2f1e8b7c90.jsonl"
        #expect(HookFields.transcriptPath(path, home: home) == path)
        #expect(HookFields.transcriptPath("~/.claude/projects/-p/x.jsonl", home: home) == "/Users/me/.claude/projects/-p/x.jsonl")
    }

    @Test(arguments: [
        "/Users/other/.claude/projects/-p/x.jsonl",
        "/Users/me/.claude/projects/x.jsonl",
        "/Users/me/.claude/projects/-p/sub/agent.jsonl",
        "/Users/me/.claude/projects/-p/x.json",
        "/Users/me/.claude/projects/-p/.jsonl",
        "/Users/me/.claude/projects/../projects/x.jsonl",
        "/Users/me/.claude/projects/-p/../x.jsonl",
        "/Users/me/.claude/projects/./x.jsonl",
        "/Users/me/.claude/projects//x.jsonl",
        "/Users/me/.claude/projects/-p/",
        "relative/.claude/projects/-p/x.jsonl",
        "~other/.claude/projects/-p/x.jsonl",
        "/Users/me/.claude/projects/-p/x\n.jsonl",
        "",
    ])
    func rejectsOtherPaths(_ path: String) {
        #expect(HookFields.transcriptPath(path, home: "/Users/me") == nil)
    }

    @Test func aRelativeHomeAcceptsNothing() {
        #expect(HookFields.transcriptPath("me/.claude/projects/-p/x.jsonl", home: "me") == nil)
    }

    @Test func modelNamesArePlainAndShort() {
        #expect(HookFields.modelName(.string("Opus 5.5")) == "Opus 5.5")
        #expect(HookFields.modelName(.string("\u{1B}[31mOpus\u{1B}[0m\n5")) == "Opus 5")
        #expect(HookFields.modelName(.string(String(repeating: "m", count: 500)))?.count == 64)
        #expect(HookFields.modelName(.string("\u{1B}[0m \n")) == nil)
        #expect(HookFields.modelName(.number(5)) == nil)
        #expect(HookFields.modelName(nil) == nil)
    }

    @Test func percentagesAreClampedAndAbsurdOnesDropped() {
        #expect(HookFields.percent(.number(42.5)) == 42.5)
        #expect(HookFields.percent(.number(0)) == 0)
        #expect(HookFields.percent(.number(100)) == 100)
        #expect(HookFields.percent(.number(150)) == 100)
        #expect(HookFields.percent(.number(200)) == 100)
        #expect(HookFields.percent(.number(200.5)) == nil)
        #expect(HookFields.percent(.number(-0.1)) == nil)
        #expect(HookFields.percent(.number(.infinity)) == nil)
        #expect(HookFields.percent(.number(.nan)) == nil)
        #expect(HookFields.percent(.string("42")) == nil)
        #expect(HookFields.percent(nil) == nil)
    }

    @Test func costsAreBounded() {
        #expect(HookFields.cost(.number(1.234)) == 1.234)
        #expect(HookFields.cost(.number(0)) == 0)
        #expect(HookFields.cost(.number(-1)) == nil)
        #expect(HookFields.cost(.number(2_000_000)) == nil)
        #expect(HookFields.cost(.number(.nan)) == nil)
        #expect(HookFields.cost(.string("1")) == nil)
    }

    @Test func resetTimesAreEpochSecondsOrISOStrings() {
        #expect(HookFields.epochSeconds(.number(1_800_000_000)) == 1_800_000_000)
        #expect(HookFields.epochSeconds(.string("2027-01-15T08:00:00Z")) == 1_800_000_000)
        #expect(HookFields.epochSeconds(.string("2027-01-15T08:00:00.500Z")) == 1_800_000_000.5)
        #expect(HookFields.epochSeconds(.string("next tuesday")) == nil)
        #expect(HookFields.epochSeconds(.string(String(repeating: "9", count: 65))) == nil)
        #expect(HookFields.epochSeconds(.number(12)) == nil)
        #expect(HookFields.epochSeconds(.number(1e12)) == nil)
        #expect(HookFields.epochSeconds(.number(.infinity)) == nil)
        #expect(HookFields.epochSeconds(.bool(true)) == nil)
        #expect(HookFields.epochSeconds(nil) == nil)
    }
}

@Suite struct HookReportTests {
    @Test func aLifecycleReportKeepsOnlyValidatedFields() {
        let input = JSONValue.object([
            "session_id": .string("abc"), "tool_name": .string("Bash"), "tool_input": .object(["command": .string("ls")]),
            "tool_response": .string(String(repeating: "x", count: 10_000)),
            "transcript_path": .string("/Users/me/.claude/projects/-p/x.jsonl"),
            "source": .string("startup"), "reason": .string("Other!"),
        ])
        let report = LifecycleReport(payload: input)
        #expect(report == LifecycleReport(
            toolName: "Bash", transcriptPath: "/Users/me/.claude/projects/-p/x.jsonl", source: "startup"))
        #expect(report.payload == .object([
            "tool_name": .string("Bash"), "transcript_path": .string("/Users/me/.claude/projects/-p/x.jsonl"),
            "source": .string("startup"),
        ]))
        #expect(LifecycleReport(payload: report.payload) == report)
    }

    @Test func anEmptyLifecycleReportIsAnEmptyObject() {
        #expect(LifecycleReport(payload: .null) == LifecycleReport())
        #expect(LifecycleReport().payload == .object([:]))
        let ended = LifecycleReport(reason: "logout")
        #expect(LifecycleReport(payload: ended.payload).reason == "logout")
    }

    @Test func aStatusReportRoundTripsThroughItsPayload() {
        let report = StatusReport(
            model: "Opus 5.5", contextUsedPercent: 42, costUSD: 1.25, fiveHourPercent: 23.5,
            fiveHourResetsAt: 1_800_003_600, sevenDayPercent: 41, sevenDayResetsAt: 1_800_400_000)
        #expect(StatusReport(payload: report.payload) == report)
        #expect(StatusReport().payload == .object([:]))
        #expect(StatusReport(payload: .object([:])) == StatusReport())
    }

    @Test func aStatusReportRevalidatesARelayedPayload() {
        let hostile = JSONValue.object([
            "model": .string("\u{1B}]0;pwned\u{07}Opus"), "context_used_percent": .number(1e9),
            "cost_usd": .number(-3), "five_hour_percent": .number(120), "five_hour_resets_at": .number(7),
            "seven_day_percent": .string("41"), "seven_day_resets_at": .string("2027-01-15T08:00:00Z"),
        ])
        #expect(StatusReport(payload: hostile) == StatusReport(
            model: "Opus", fiveHourPercent: 100, sevenDayResetsAt: 1_800_000_000))
    }
}

@Suite struct StatusProtocolTests {
    private func roundTrip<T: Codable & Equatable>(_ value: T) throws {
        let data = try LineCodec.encode(value)
        #expect(try LineCodec.decode(T.self, from: data.dropLast()) == value)
    }

    private static let withStatus = SessionInfo(
        id: "s-1", name: "alpha", projectPath: "/p", status: .working, lastActivity: Fixtures.date, task: nil,
        model: "Opus 5.5", contextUsedPercent: 42.5, costUSD: 0.75)

    @Test func statusLineFieldsRoundTrip() throws {
        try roundTrip(Self.withStatus)
        try roundTrip(Fixtures.session)
    }

    @Test func absentStatusLineFieldsAreOmitted() throws {
        let json = String(decoding: try LineCodec.encode(Fixtures.session), as: UTF8.self)
        #expect(!json.contains("model"))
        #expect(!json.contains("contextUsedPercent"))
        #expect(!json.contains("costUSD"))
        let full = String(decoding: try LineCodec.encode(Self.withStatus), as: UTF8.self)
        #expect(full.contains(#""model":"Opus 5.5""#))
        #expect(full.contains(#""contextUsedPercent":42.5"#))
    }

    @Test func malformedStatusLineFieldsDecodeAsNil() throws {
        let json = #"{"id":"s","name":"n","projectPath":"/p","status":"idle","lastActivity":"2027-01-15T08:00:00Z","#
            + #""model":7,"contextUsedPercent":"lots","costUSD":{}}"#
        let session = try LineCodec.decode(SessionInfo.self, from: Data(json.utf8))
        #expect(session.model == nil)
        #expect(session.contextUsedPercent == nil)
        #expect(session.costUSD == nil)
        #expect(session.status == .idle)
    }

    @Test func statusChangesKeepTheStatusLineFields() {
        let idle = Self.withStatus.with(status: .idle, lastActivity: Fixtures.date)
        #expect(idle.model == "Opus 5.5")
        #expect(idle.contextUsedPercent == 42.5)
        #expect(idle.costUSD == 0.75)
        let cleared = idle.with(model: nil, contextUsedPercent: nil, costUSD: nil)
        #expect(cleared == idle.with(model: nil, contextUsedPercent: nil, costUSD: nil))
        #expect(cleared.status == .idle)
        #expect(cleared.model == nil)
    }

    @Test func usageEventsRoundTrip() throws {
        let usage = SubscriptionUsage(
            fiveHourPercent: 23.5, fiveHourResetsAt: Fixtures.date, sevenDayPercent: 41,
            sevenDayResetsAt: Fixtures.date.addingTimeInterval(86_400), observedAt: Fixtures.date)
        try roundTrip(HostEvent.usage(usage))
        try roundTrip(ServerMessage.event(seq: 9, .usage(usage)))
        let sparse = SubscriptionUsage(
            fiveHourPercent: nil, fiveHourResetsAt: nil, sevenDayPercent: 3, sevenDayResetsAt: nil, observedAt: Fixtures.date)
        try roundTrip(HostEvent.usage(sparse))
        let json = String(decoding: try LineCodec.encode(HostEvent.usage(sparse)), as: UTF8.self)
        #expect(!json.contains("fiveHour"))
        #expect(json.hasPrefix(#"{"usage":{"_0":"#))
    }

    @Test func usageFromAPeerWithFewerFieldsDecodes() throws {
        let event = try LineCodec.decode(
            HostEvent.self, from: Data(#"{"usage":{"_0":{"observedAt":"2027-01-15T08:00:00Z"}}}"#.utf8))
        guard case .usage(let usage) = event else {
            Issue.record("expected usage, got \(event)")
            return
        }
        #expect(usage.fiveHourPercent == nil)
        #expect(usage.sevenDayResetsAt == nil)
    }

    @Test func sameLimitsIgnoresWhenTheyWereObserved() {
        let first = SubscriptionUsage(
            fiveHourPercent: 1, fiveHourResetsAt: Fixtures.date, sevenDayPercent: 2, sevenDayResetsAt: nil,
            observedAt: Fixtures.date)
        let later = SubscriptionUsage(
            fiveHourPercent: 1, fiveHourResetsAt: Fixtures.date, sevenDayPercent: 2, sevenDayResetsAt: nil,
            observedAt: Fixtures.date.addingTimeInterval(60))
        #expect(first.sameLimits(as: later))
        #expect(first != later)
        let changes = [
            SubscriptionUsage(fiveHourPercent: 9, fiveHourResetsAt: Fixtures.date, sevenDayPercent: 2, sevenDayResetsAt: nil, observedAt: Fixtures.date),
            SubscriptionUsage(fiveHourPercent: 1, fiveHourResetsAt: nil, sevenDayPercent: 2, sevenDayResetsAt: nil, observedAt: Fixtures.date),
            SubscriptionUsage(fiveHourPercent: 1, fiveHourResetsAt: Fixtures.date, sevenDayPercent: 3, sevenDayResetsAt: nil, observedAt: Fixtures.date),
            SubscriptionUsage(fiveHourPercent: 1, fiveHourResetsAt: Fixtures.date, sevenDayPercent: 2, sevenDayResetsAt: Fixtures.date, observedAt: Fixtures.date),
        ]
        for changed in changes {
            #expect(!first.sameLimits(as: changed))
        }
    }

    @Test func hookKindsUseTheirArgumentNames() throws {
        #expect(HookKind.statusLine.rawValue == "statusline")
        #expect(HookKind(rawValue: "sessionStart") == .sessionStart)
        #expect(HookKind.allCases.count == 15)
        for kind in HookKind.allCases {
            try roundTrip(HookEnvelope(kind: kind, sessionId: "s", requestId: UUID(), payload: .object([:])).kind)
        }
    }
}
