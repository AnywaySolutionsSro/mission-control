import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// A gate that admits while `budget` lasts and records what it held and charged.
final class RecordingGate: Sendable {
    let state = Mutex<(budget: Double, reserved: [Double], settled: [(Double, Double)])>((1000, [], []))

    init(budget: Double = 1000) {
        state.withLock { $0.budget = budget }
    }

    var gate: SupervisorSpendGate {
        SupervisorSpendGate(
            reserve: { amount in
                self.state.withLock { state in
                    guard amount <= state.budget else { return "over budget" }
                    state.reserved.append(amount)
                    return nil
                }
            },
            settle: { reserved, charged, _ in self.state.withLock { $0.settled.append((reserved, charged)) } })
    }

    var settled: [(Double, Double)] { state.withLock { $0.settled } }
    var reserved: [Double] { state.withLock { $0.reserved } }
}

private func withAgent(
    _ replies: [FakeHTTP.Reply], keys: FakeKeys = FakeKeys(), kind: SupervisorRunKind = .summary,
    gate: RecordingGate = RecordingGate(),
    _ body: (Result<SupervisorAnswer, SupervisorAgentError>, FakeHTTP, RecordingGate, TempProject) throws -> Void
) async throws {
    let project = try TempProject()
    defer { project.cleanup() }
    let http = FakeHTTP(replies)
    let agent = SupervisorAgent(client: AnthropicClient(http: http), keys: keys)
    let fence = UntrustedFence(nonce: "fixednonce")
    let task = SupervisorTask(
        kind: kind, system: "system text", user: "user text", files: ProjectFiles(root: project.root)!, fence: fence)
    let result = await agent.run(task, gate: gate.gate)
    try body(result, http, gate, project)
}

@Suite struct SupervisorAgentTests {
    @Test func simpleAnswer() async throws {
        try await withAgent([.reply(Responses.text("All good."))]) { result, http, gate, _ in
            #expect(result == .success(.text("All good.")))
            let request = try #require(http.requests.first)
            #expect(request.json["model"] == .string("claude-haiku-5-5"))
            #expect(request.json["max_tokens"] == .number(2048))
            #expect(request.json["system"] == .string("system text"))
            #expect(request.json["tool_choice"] == .object(["type": .string("auto")]))
            #expect(request.json["messages"] == .array([.object(["role": .string("user"), "content": .array([.object([
                "type": .string("text"), "text": .string("user text"), "cache_control": SupervisorAgent.cacheBreakpoint,
            ])])])]))
            #expect(!request.text.contains(testKey))
            #expect(request.headers["x-api-key"] == testKey)
            // Haiku: 1000 in × $1 + 100 out × $5 per MTok, plus 5 %.
            #expect(gate.settled.count == 1)
            #expect(abs(gate.settled[0].1 - 0.0015 * 1.05) < 1e-12)
            #expect(gate.reserved[0] == gate.settled[0].0)
        }
    }

    @Test func toolLoopFencesResults() async throws {
        let replies: [FakeHTTP.Reply] = [
            .reply(Responses.toolUse("read_file", .object(["path": .string("README.md")]), id: "t1")),
            .reply(Responses.text("Summary.")),
        ]
        try await withAgent(replies) { result, http, gate, _ in
            #expect(result == .success(.text("Summary.")))
            #expect(http.requests.count == 2)
            #expect(gate.settled.count == 2)
            guard case .array(let messages)? = http.requests[1].json["messages"] else {
                Issue.record("no messages")
                return
            }
            #expect(messages.count == 3)
            #expect(messages[1]["role"] == .string("assistant"))
            let toolResult = messages[2]["content"]?.arrayFirst
            #expect(toolResult?["tool_use_id"] == .string("t1"))
            #expect(toolResult?["is_error"] == .bool(false))
            let content = toolResult?["content"]?.stringValue ?? ""
            #expect(content.hasPrefix("<untrusted-data-fixednonce>\nsource: tool read_file\n     1\t# Demo"))
            #expect(content.hasSuffix("</untrusted-data-fixednonce>"))
        }
    }

    @Test func lastRequestMayNotCallReadTools() async throws {
        let loop = Array(repeating: FakeHTTP.Reply.reply(Responses.toolUse("list_dir", .object(["path": .string(".")]))), count: 8)
        try await withAgent(loop) { result, http, _, _ in
            #expect(result == .failure(.noAnswer("the model kept calling tools")))
            #expect(http.requests.count == SupervisorRunKind.summary.maxRequests)
            #expect(http.requests.last?.json["tool_choice"] == .object(["type": .string("none")]))
        }
        try await withAgent(loop, kind: .ideas) { _, http, _, _ in
            #expect(http.requests.last?.json["tool_choice"]
                == .object(["type": .string("tool"), "name": .string("submit_ideas")]))
        }
    }

    @Test func ideasComeFromSubmitIdeas() async throws {
        try await withAgent([.reply(Responses.ideas([Responses.idea("One")]))], kind: .ideas) { result, http, _, _ in
            #expect(result == .success(.ideas(.object(["ideas": .array([Responses.idea("One")])]))))
            #expect(http.requests[0].json["model"] == .string("claude-sonnet-5-5"))
            #expect(http.requests[0].json["max_tokens"] == .number(4096))
        }
        try await withAgent([.reply(Responses.toolUse("submit_ideas", .null))], kind: .ideas) { result, _, _, _ in
            #expect(result == .success(.ideas(.null)))
        }
        let bare = Responses.message([.object(["type": .string("tool_use"), "name": .string("submit_ideas")])], stop: "tool_use")
        try await withAgent([.reply(bare)], kind: .ideas) { result, _, _, _ in
            #expect(result == .success(.ideas(.null)))
        }
        try await withAgent([.reply(Responses.text("Here are ideas"))], kind: .ideas) { result, _, _, _ in
            #expect(result == .failure(.noAnswer("no ideas were submitted")))
        }
    }

    @Test func submitIdeasIsOnlyATerminalToolForIdeasRuns() async throws {
        let replies: [FakeHTTP.Reply] = [.reply(Responses.ideas([])), .reply(Responses.text("ok"))]
        try await withAgent(replies, kind: .chat) { result, http, _, _ in
            #expect(result == .success(.text("ok")))
            let content = http.requests[1].json["messages"]?.arrayItem(2)?["content"]?.arrayFirst
            #expect(content?["is_error"] == .bool(true))
        }
    }

    @Test func oddContentBlocks() async throws {
        // A tool_use block without name, id or input gets an error result.
        let bare = Responses.message([.object(["type": .string("tool_use")])], stop: "tool_use")
        try await withAgent([.reply(bare), .reply(Responses.text("done"))]) { result, http, _, _ in
            #expect(result == .success(.text("done")))
            let content = http.requests[1].json["messages"]?.arrayItem(2)?["content"]?.arrayFirst
            #expect(content?["tool_use_id"] == .string(""))
            #expect(content?["is_error"] == .bool(true))
        }
        // A final answer keeps only its text blocks.
        let mixed = Responses.message([
            .object(["type": .string("tool_use"), "id": .string("x"), "name": .string("list_dir"), "input": .null]),
            .object(["type": .string("text"), "text": .string("final")]),
        ], stop: "end_turn")
        try await withAgent([.reply(mixed)]) { result, _, _, _ in
            #expect(result == .success(.text("final")))
        }
    }

    @Test func emptyAnswers() async throws {
        try await withAgent([.reply(Responses.message([], stop: "max_tokens"))]) { result, _, _, _ in
            #expect(result == .failure(.noAnswer("empty answer (max_tokens)")))
        }
        // tool_use stop with no tool blocks ends the run too.
        try await withAgent([.reply(Responses.message([], stop: "tool_use"))]) { result, _, _, _ in
            #expect(result == .failure(.noAnswer("empty answer (tool_use)")))
        }
    }

    @Test func missingOrBadKeySendsNothing() async throws {
        for key in [nil, "", "has space", String(repeating: "k", count: 513), "tab\tkey"] {
            try await withAgent([], keys: FakeKeys(key)) { result, http, gate, _ in
                #expect(result == .failure(.missingAPIKey))
                #expect(http.requests.isEmpty)
                #expect(gate.reserved.isEmpty)
            }
        }
    }

    @Test func refusedByTheGate() async throws {
        try await withAgent([], gate: RecordingGate(budget: 0)) { result, http, _, _ in
            #expect(result == .failure(.refused("over budget")))
            #expect(http.requests.isEmpty)
        }
    }

    @Test func runCapStopsBeforeTheNextRequest() async throws {
        let expensive = Responses.message(
            [.object(["type": .string("tool_use"), "id": .string("t"), "name": .string("list_dir"), "input": .object(["path": .string(".")])])],
            stop: "tool_use", usage: Responses.usage(input: 150_000, output: 0))
        try await withAgent([.reply(expensive), .reply(expensive), .reply(expensive)]) { result, http, _, _ in
            #expect(result == .failure(.runCap))
            #expect(http.requests.count == 2)
        }
    }

    @Test func apiErrorsAndWhatTheyCharge() async throws {
        try await withAgent([.reply(Responses.error(401))]) { result, _, gate, _ in
            #expect(result == .failure(.api(.keyRejected)))
            #expect(gate.settled.map(\.1) == [0])
        }
        try await withAgent([.fail]) { result, _, gate, _ in
            #expect(result == .failure(.api(.transport)))
            #expect(gate.settled[0].1 == gate.settled[0].0)
        }
        try await withAgent([.reply(HTTPReply(status: 200, body: Data("{}".utf8)))]) { result, _, gate, _ in
            #expect(result == .failure(.api(.badResponse("not a Messages API response"))))
            #expect(gate.settled[0].1 == gate.settled[0].0)
        }
    }
}

extension JSONValue {
    var arrayFirst: JSONValue? { arrayItem(0) }

    func arrayItem(_ index: Int) -> JSONValue? {
        guard case .array(let items) = self, items.indices.contains(index) else { return nil }
        return items[index]
    }
}
