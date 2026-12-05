import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// A run answers before it runs out, and its requests are marked for the prompt cache.
@Suite struct SupervisorAgentBudgetTests {
    static let fence = UntrustedFence(nonce: "budgetnonce")

    static func chatTask(_ project: TempProject) -> SupervisorTask {
        SupervisorTask(kind: .chat, system: "s", user: "u", files: ProjectFiles(root: project.root), fence: fence)
    }

    static let twoRounds: [JSONValue] = [
        .object(["role": .string("user"), "content": .string("u")]),
        .object(["role": .string("assistant"), "content": .array([
            .object(["type": .string("tool_use"), "id": .string("t1"), "name": .string("list_dir"), "input": .object([:])]),
        ])]),
        .object(["role": .string("user"), "content": .array([
            .object(["type": .string("tool_result"), "tool_use_id": .string("t1"), "content": .string("a")]),
            .object(["type": .string("tool_result"), "tool_use_id": .string("t2"), "content": .string("b")]),
        ])]),
    ]

    static func decode(_ data: Data) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: data)
    }

    /// How often `key` appears anywhere in `value`.
    static func count(of key: String, in value: JSONValue) -> Int {
        switch value {
        case .object(let fields): fields.reduce(fields[key] == nil ? 0 : 1) { $0 + count(of: key, in: $1.value) }
        case .array(let items): items.reduce(0) { $0 + count(of: key, in: $1) }
        default: 0
        }
    }

    static func lastBlock(of messages: JSONValue?) -> JSONValue? {
        guard case .array(let items)? = messages, case .array(let blocks)? = items.last?["content"] else { return nil }
        return blocks.last
    }

    @Test func theRequestBeforeAnEmptyPurseIsTheLast() {
        #expect(SupervisorAgent.isLast(request: 2, maxRequests: 8, spent: 0.10, worst: 0.21, cap: 0.50))
        #expect(!SupervisorAgent.isLast(request: 2, maxRequests: 8, spent: 0.05, worst: 0.20, cap: 0.50))
        #expect(SupervisorAgent.isLast(request: 8, maxRequests: 8, spent: 0, worst: 0.01, cap: 0.50))
    }

    /// The first reply is charged just enough that the second request, however small, must
    /// be the last: `cap - 2 × (the output part of the worst case) + $0.001`. The second
    /// request then still fits the cap while its body stays under `maxBody` (about 24 KB; a
    /// chat body is about 8 KB now, and tool definitions are bounded at 20 KiB). Checked below.
    @Test func aRunThatCannotAffordAnotherRoundAnswersInstead() async throws {
        let project = try TempProject()
        defer { project.cleanup() }
        let kind = SupervisorRunKind.chat
        let price = ModelPrice.of(kind.model)
        let minimumWorst = price.worstCase(requestBytes: 0, maxTokens: kind.maxTokens) * BudgetPolicy.costMargin
        let charge = kind.runCapUSD - 2 * minimumWorst + 0.001
        let tokens = (charge / BudgetPolicy.costMargin / price.inputPerMTok * 1_000_000).rounded(.up)
        let expensive = Responses.message(
            [.object(["type": .string("tool_use"), "id": .string("t"), "name": .string("read_file"),
                      "input": .object(["path": .string("README.md")])])],
            stop: "tool_use", usage: Responses.usage(input: tokens, output: 0))
        let http = FakeHTTP([.reply(expensive), .reply(Responses.text("done"))])
        let agent = SupervisorAgent(client: AnthropicClient(http: http), keys: FakeKeys())
        let result = await agent.run(Self.chatTask(project), gate: RecordingGate().gate)
        #expect(result == .success(.text("done")))
        #expect(http.requests.count == 2)
        #expect(http.requests[0].json["tool_choice"] == .object(["type": .string("auto")]))
        #expect(http.requests[1].json["tool_choice"] == .object(["type": .string("none")]))
        // The body the derivation holds for: its worst case must still fit what the cap leaves.
        let left = kind.runCapUSD - Double(tokens) * price.inputPerMTok / 1_000_000 * BudgetPolicy.costMargin
        let maxBody = (left / BudgetPolicy.costMargin - minimumWorst / BudgetPolicy.costMargin)
            / price.cacheWritePerMTok * 1_000_000 * 3
        #expect(maxBody > 20_000 && maxBody < 26_000)
        #expect(Double(http.requests[1].body.count) < maxBody)
    }

    /// Eight 16 KiB reads in one reply: the summary's 64 KiB allowance covers the first ones,
    /// the rest are refused by the same allowance, and the run still answers.
    @Test func aRunThatReadsEverythingStillAnswers() async throws {
        let project = try TempProject()
        defer { project.cleanup() }
        let line = String(repeating: "x", count: 63)
        try project.write("big.txt", Array(repeating: line, count: 256).joined(separator: "\n"))
        let uses = (1...8).map { index in
            JSONValue.object([
                "type": .string("tool_use"), "id": .string("r\(index)"), "name": .string("read_file"),
                "input": .object(["path": .string("big.txt")]),
            ])
        }
        let http = FakeHTTP([.reply(Responses.message(uses, stop: "tool_use")), .reply(Responses.text("done"))])
        let agent = SupervisorAgent(client: AnthropicClient(http: http), keys: FakeKeys())
        let task = SupervisorTask(kind: .summary, system: "s", user: "u", files: ProjectFiles(root: project.root), fence: Self.fence)
        #expect(await agent.run(task, gate: RecordingGate().gate) == .success(.text("done")))
        let results = try #require(http.requests[1].json["messages"]?.arrayItem(2)?["content"]?.arrayValue)
        #expect(results.count == 8)
        let refused = results.filter { $0["content"]?.stringValue?.contains(RunAllowance.noBytes) == true }
        #expect(refused.count == 4)
        #expect(refused.allSatisfy { $0["is_error"] == .bool(true) })
        #expect(results.prefix(4).allSatisfy { $0["is_error"] == .bool(false) })
    }

    @Test func theLastToolAndTheNewestBlockAreTheOnlyCacheBreakpoints() throws {
        let project = try TempProject()
        defer { project.cleanup() }
        let json = try Self.decode(SupervisorAgent.body(Self.chatTask(project), messages: Self.twoRounds, last: false))
        #expect(json["tools"]?.arrayValue?.last?["cache_control"] == SupervisorAgent.cacheBreakpoint)
        #expect(Self.lastBlock(of: json["messages"])?["cache_control"] == SupervisorAgent.cacheBreakpoint)
        #expect(Self.lastBlock(of: json["messages"])?["tool_use_id"] == .string("t2"))
        #expect(Self.count(of: "cache_control", in: json) == 2)
        #expect(SupervisorAgent.cacheBreakpoint == .object(["type": .string("ephemeral")]))
    }

    @Test func aFirstRequestWrapsTheUserTextInOneCachedBlock() throws {
        let project = try TempProject()
        defer { project.cleanup() }
        let first: [JSONValue] = [.object(["role": .string("user"), "content": .string("hello")])]
        let json = try Self.decode(SupervisorAgent.body(Self.chatTask(project), messages: first, last: false))
        #expect(json["messages"]?.arrayFirst?["content"] == .array([.object([
            "type": .string("text"), "text": .string("hello"), "cache_control": SupervisorAgent.cacheBreakpoint,
        ])]))
        #expect(json["messages"]?.arrayFirst?["role"] == .string("user"))
    }

    @Test func aRunWithoutToolsHasNoBreakpoint() throws {
        let task = SupervisorTask(kind: .summary, system: "s", user: "u", files: nil, fence: Self.fence)
        let first: [JSONValue] = [.object(["role": .string("user"), "content": .string("hello")])]
        for last in [false, true] {
            let json = try Self.decode(SupervisorAgent.body(task, messages: first, last: last))
            #expect(json["tools"] == nil)
            #expect(Self.count(of: "cache_control", in: json) == 0)
            #expect(json["messages"] == .array(first))
        }
        // A projectless ideas run is offered only submit_ideas: one request, nothing cached.
        let ideas = SupervisorTask(kind: .ideas, system: "s", user: "u", files: nil, fence: Self.fence)
        let json = try Self.decode(SupervisorAgent.body(ideas, messages: first, last: false))
        #expect(json.toolNames == [SupervisorTools.submitIdeas])
        #expect(Self.count(of: "cache_control", in: json) == 0)
    }

    @Test func theLastRequestCachesOnlyTheDefinitions() throws {
        let project = try TempProject()
        defer { project.cleanup() }
        let json = try Self.decode(SupervisorAgent.body(Self.chatTask(project), messages: Self.twoRounds, last: true))
        #expect(json["tools"]?.arrayValue?.last?["cache_control"] == SupervisorAgent.cacheBreakpoint)
        #expect(Self.count(of: "cache_control", in: json) == 1)
        #expect(json["messages"] == .array(Self.twoRounds))
    }

    @Test func oneSwitchTurnsCachingOff() throws {
        let project = try TempProject()
        defer { project.cleanup() }
        #expect(SupervisorAgent.cachesPrompt)
        let json = try Self.decode(
            SupervisorAgent.body(Self.chatTask(project), messages: Self.twoRounds, last: false, caching: false))
        #expect(Self.count(of: "cache_control", in: json) == 0)
        #expect(json["tools"]?.arrayValue?.isEmpty == false)
        #expect(json["messages"] == .array(Self.twoRounds))
    }

    /// Reservations hold at least what the body costs if every byte of it is written to the
    /// cache (1.25x input) at three bytes per token, plus all the output it may produce. Real
    /// text runs at about four bytes per token, so this is an overestimate for any body.
    @Test func theWorstCaseCoversTheBodyFullyCacheWritten() {
        for model in SupervisorRunKind.allowedModels {
            let price = ModelPrice.of(model)
            for bytes in [0, 1, 2, 3, 1000, 64 << 10, 1 << 20] {
                var written = SupervisorUsage()
                written.cacheCreationTokens = bytes / 3
                written.outputTokens = 2048
                #expect(price.worstCase(requestBytes: bytes, maxTokens: 2048) >= price.cost(written))
                var plain = written
                plain.inputTokens = plain.cacheCreationTokens
                plain.cacheCreationTokens = 0
                #expect(price.worstCase(requestBytes: bytes, maxTokens: 2048) >= price.cost(plain))
            }
        }
    }

    @Test func oddMessagesAreLeftAsTheyAre() {
        let odd: [[JSONValue]] = [
            [], [.string("not an object")], [.object(["role": .string("user")])],
            [.object(["role": .string("user"), "content": .array([])])],
            // An empty first text stays a string: an empty text block is refused by the API.
            [.object(["role": .string("user"), "content": .string("")])],
        ]
        for messages in odd {
            #expect(SupervisorAgent.cached(messages) == messages)
        }
        #expect(SupervisorAgent.withBreakpoint(.string("x")) == .string("x"))
    }

    @Test func theNewProposalsHaveTheirOwnDefaultText() {
        let id = UUID()
        #expect(SupervisorAgent.defaultText(for: .gitAction(target: .project(path: "/p"), action: .push))
            == "Here is a git action you can review. Nothing runs until you confirm it.")
        #expect(SupervisorAgent.defaultText(for: .saveNote(projectPath: "/p", text: "n"))
            == "Here is a note I can keep for this project. It is saved only if you save it.")
        #expect(SupervisorAgent.defaultText(for: .sessionControl(sessionId: "s", control: .interrupt, reason: ""))
            == "Here is what I suggest for that session. Nothing happens until you click.")
        #expect(SupervisorAgent.defaultText(for: .reviewDecision(decisionId: id, suggestion: nil, reason: ""))
            == "Here is that request. The decision is yours.")
    }
}

extension JSONValue {
    var arrayValue: [JSONValue]? {
        if case .array(let items) = self { return items }
        return nil
    }
}
