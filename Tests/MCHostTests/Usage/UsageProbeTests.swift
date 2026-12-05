import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// USG1: the short-lived, read-only probes that read each agent's subscription windows while
/// none of its sessions runs. Scripted processes only; nothing real is started.
@Suite(.timeLimit(.minutes(1))) struct UsageProbeTests {
    typealias S = CodexStep
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let clock: @Sendable () -> Date = { now }
    /// A sleep that ends at once: the probe's time limit has passed.
    static let elapsed: @Sendable (Duration) async throws -> Void = { _ in }

    /// `account/rateLimits/read`'s answer, as recorded (`codex/handshake-reads.agentscript`).
    static let rateLimits: JSONValue = [
        "ordinaryUsageAllowed": true,
        "rateLimits": [
            "limitId": "codex", "primary": ["usedPercent": 12, "windowDurationMins": 300, "resetsAt": 1_800_003_600],
            "secondary": ["usedPercent": 40, "windowDurationMins": 10_080, "resetsAt": 1_800_600_000], "rateLimitReachedType": .null,
        ],
        "rateLimitsByLimitId": .null, "rateLimitResetCredits": .null, "accountId": "<redacted>", "rateLimitUpsell": .null,
    ]

    static func codexSteps(userAgent: JSONValue = "octopod/0.172.0", answer: AgentScript.Step = S.reply(rateLimits)) -> [AgentScript.Step] {
        [
            S.expect("initialize"), S.reply(["userAgent": userAgent]), .expect(["method": "initialized"], capture: [:]),
            S.note("account/updated", ["authMode": "chatgpt"]), S.expect("account/rateLimits/read"), answer,
        ]
    }

    static func codex(_ steps: [AgentScript.Step], startFailure: TransportFailure? = nil) async -> (Result<AgentLimits, UsageProbeFailure>, ScriptedTransport) {
        let transport = ScriptedTransport(AgentScript(steps: steps), startFailure: startFailure, recordsIssues: false)
        return (await CodexUsageProbe.read(transport: transport, clock: clock), transport)
    }

    // MARK: Codex

    @Test func codexIsAskedOnlyForItsLimitsAndStopped() async throws {
        let (result, transport) = await Self.codex(Self.codexSteps())
        let limits = try result.get()
        #expect(transport.written.map { $0["method"]?.stringValue } == ["initialize", "initialized", "account/rateLimits/read"])
        #expect(transport.stopCalls == 1)
        #expect(limits.windows.map(\.windowMinutes) == [300, 10_080])
        #expect(limits.windows.map(\.usedPercent) == [12, 40])
        #expect(limits.windows.first?.resetsAt == Date(timeIntervalSince1970: 1_800_003_600))
        #expect(limits.observedAt == Self.now && !limits.rejected)
    }

    @Test func codexFailuresReadNothingAndStopTheProcess() async {
        let cases: [([AgentScript.Step], UsageProbeFailure)] = [
            (Self.codexSteps(userAgent: "octopod/0.99.0"), .unsupported),
            (Array(Self.codexSteps(userAgent: .null).prefix(2)), .unsupported),
            (Self.codexSteps(answer: S.error(-32_600, "no")), .refused),
            (Self.codexSteps(answer: S.reply(["rateLimits": .null])), .unreadable),
            (Self.codexSteps(answer: S.reply(["other": 1])), .unreadable),
            (Self.codexSteps(answer: S.reply(["rateLimits": ["primary": ["usedPercent": "x"]]])), .unreadable),
            ([S.expect("initialize"), .exit(1, stderr: "")], .ended),
            ([.exit(1, stderr: "")], .writeFailed),
        ]
        for (steps, failure) in cases {
            let (result, transport) = await Self.codex(steps)
            #expect(result == .failure(failure))
            #expect(transport.stopCalls == 1)
        }
        let (spawn, _) = await Self.codex([], startFailure: .spawnFailed(errno: 2))
        #expect(spawn == .failure(.spawn))
    }

    /// Hostile output: endless notifications, oversized lines and a long line are bounded.
    @Test func codexOutputIsBounded() async {
        let noise = (0..<UsageProbeLines.maxLines).map { _ in S.note("warning", ["message": "x"]) }
        let (flood, _) = await Self.codex([S.expect("initialize")] + noise + [S.reply(["userAgent": "octopod/0.172.0"])])
        #expect(flood == .failure(.tooMuchOutput))
        // The budget is for the whole read: noise after the first answer uses up what is left.
        let late = Array(Self.codexSteps().prefix(5)) + noise
        #expect(await Self.codex(late).0 == .failure(.tooMuchOutput))
        let long = String(repeating: "a", count: UsageProbeLines.maxLineBytes + 1)
        let skipped: [AgentScript.Step] = [
            S.expect("initialize"), .oversized(bytes: 1 << 20, delayMs: 0),
            .sendRaw(#"{"id":1,"result":{"userAgent":"octopod/0.172.0","x":""# + long + #""}}"#, delayMs: 0),
        ]
        // The oversized and the long line are passed over unread; then the process ends.
        let (result, _) = await Self.codex(skipped + [.exit(0, stderr: "")])
        #expect(result == .failure(.ended))
    }

    @Test func aProbeThatDoesNotAnswerInTimeIsStopped() async {
        let transport = ScriptedTransport(AgentScript(steps: [S.expect("initialize")]), recordsIssues: false)
        let result = await CodexUsageProbe.read(transport: transport, clock: Self.clock, timeLimit: .seconds(20), sleep: Self.elapsed)
        #expect(result == .failure(.timedOut))
        #expect(transport.stopCalls == 1)
    }

    // MARK: Claude

    static let claudeNow = ISO8601DateFormatter().date(from: "2026-12-20T00:00:00Z")!

    /// `claude/usage.agentscript` up to the answer to `get_usage`.
    static var claudeSteps: [AgentScript.Step] {
        Array(AgentScript.fixture("claude/usage").steps.prefix(5))
    }

    static func claude(_ steps: [AgentScript.Step]) async -> (Result<AgentLimits, UsageProbeFailure>, ScriptedTransport) {
        let transport = ScriptedTransport(AgentScript(steps: steps), recordsIssues: false)
        let now = claudeNow
        return (await ClaudeUsageProbe.read(transport: transport, clock: { now }), transport)
    }

    static func initialize(_ response: JSONValue) -> [AgentScript.Step] {
        [
            .expect(["type": "control_request", "request": ["subtype": "initialize"]], capture: ["rid": "request_id"]),
            // The user's SessionStart hook runs before the answer (`claude/handshake.agentscript`).
            .send(["type": "system", "subtype": "hook_started", "hook_event": "SessionStart"], delayMs: 0),
            .send(["type": "control_response", "response": ["subtype": "success", "request_id": "${rid}", "response": response]], delayMs: 0),
        ]
    }

    @Test func claudeIsAskedOnlyForItsUsageWithNoMessage() async throws {
        let (result, transport) = await Self.claude(Self.claudeSteps)
        let limits = try result.get()
        #expect(transport.written.map { $0["request"]?["subtype"]?.stringValue } == ["initialize", "get_usage"])
        #expect(!transport.written.contains { $0["type"] == "user" })
        #expect(transport.stopCalls == 1)
        // The fixture's `rate_limits`: 37 % of five hours (resets 2027-01-01T05:00Z), 12 % of seven days.
        #expect(limits.windows.map(\.windowMinutes) == [300, 10_080])
        #expect(limits.windows.map(\.usedPercent) == [37, 12])
        #expect(limits.windows.first?.resetsAt == ISO8601DateFormatter().date(from: "2027-01-01T05:00:00Z"))
        #expect(limits.windows.last?.resetsAt == nil)
        #expect(ClaudeUsageProbe.arguments == ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose"])
    }

    @Test func claudeRefusesAnythingButASubscriptionOfItsOwnVersion() async {
        let ok: JSONValue = ["account": ["subscriptionType": "Claude Ultra", "apiProvider": "firstParty"], "claude_code_version": "2.1.332"]
        let cases: [(JSONValue, UsageProbeFailure)] = [
            (["account": ["apiProvider": "firstParty"], "claude_code_version": "2.1.332"], .notSubscription),
            (["account": ["subscriptionType": "Max", "apiProvider": "bedrock"], "claude_code_version": "2.1.332"], .notSubscription),
            (["account": ok["account"]!, "claude_code_version": "2.1.300"], .unsupported),
            (["account": ok["account"]!], .unsupported),
            (.string("not an object"), .unreadable),
        ]
        for (response, failure) in cases {
            let (result, transport) = await Self.claude(Self.initialize(response))
            #expect(result == .failure(failure))
            #expect(transport.written.count == 1)
        }
        let refused: [AgentScript.Step] = [
            .expect(["type": "control_request", "request": ["subtype": "initialize"]], capture: ["rid": "request_id"]),
            .send(["type": "control_response", "response": ["subtype": "error", "request_id": "${rid}", "error": "no"]], delayMs: 0),
        ]
        #expect(await Self.claude(refused).0 == .failure(.refused))
        let noWindows = Self.initialize(ok) + [
            .expect(["type": "control_request", "request": ["subtype": "get_usage"]], capture: ["rq": "request_id"]),
            .send(["type": "control_response", "response": ["subtype": "success", "request_id": "${rq}", "response": ["rate_limits": [:]]]], delayMs: 0),
        ]
        #expect(await Self.claude(noWindows).0 == .failure(.unreadable))
        // Claude's output is bounded too.
        let noise = (0..<UsageProbeLines.maxLines).map { _ in AgentScript.Step.send(["type": "system", "subtype": "status"], delayMs: 0) }
        let flood: [AgentScript.Step] = [.expect(["type": "control_request", "request": ["subtype": "initialize"]], capture: [:])] + noise
        #expect(await Self.claude(flood).0 == .failure(.tooMuchOutput))
    }
}
