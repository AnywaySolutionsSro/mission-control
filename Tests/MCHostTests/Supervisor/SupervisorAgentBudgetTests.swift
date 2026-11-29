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
        #expect(SupervisorAgent.isLast(request: 2, spent: 0.10, worst: 0.21, cap: 0.50))
        #expect(!SupervisorAgent.isLast(request: 2, spent: 0.05, worst: 0.20, cap: 0.50))
        #expect(SupervisorAgent.isLast(request: 8, spent: 0, worst: 0.01, cap: 0.50))
    }

    /// The first reply is charged about $0.43 of the chat's $0.50: the second request still
    /// fits, a third would not, so the second is sent as the last.
    @Test func aRunThatCannotAffordAnotherRoundAnswersInstead() async throws {
        let project = try TempProject()
        defer { project.cleanup() }
        let expensive = Responses.message(
            [.object(["type": .string("tool_use"), "id": .string("t"), "name": .string("read_file"),
                      "input": .object(["path": .string("README.md")])])],
            stop: "tool_use", usage: Responses.usage(input: 135_000, output: 0))
        let http = FakeHTTP([.reply(expensive), .reply(Responses.text("done"))])
        let agent = SupervisorAgent(client: AnthropicClient(http: http), keys: FakeKeys())
        let result = await agent.run(Self.chatTask(project), gate: RecordingGate().gate)
        #expect(result == .success(.text("done")))
        #expect(http.requests.count == 2)
        #expect(http.requests[0].json["tool_choice"] == .object(["type": .string("auto")]))
        #expect(http.requests[1].json["tool_choice"] == .object(["type": .string("none")]))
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

    @Test func aRunWithoutToolsHasOnlyTheMessageBreakpoint() throws {
        let task = SupervisorTask(kind: .summary, system: "s", user: "u", files: nil, fence: Self.fence)
        let first: [JSONValue] = [.object(["role": .string("user"), "content": .string("hello")])]
        let json = try Self.decode(SupervisorAgent.body(task, messages: first, last: true))
        #expect(json["tools"] == nil)
        #expect(Self.count(of: "cache_control", in: json) == 1)
    }

    @Test func oddMessagesAreLeftAsTheyAre() {
        let odd: [[JSONValue]] = [
            [], [.string("not an object")], [.object(["role": .string("user")])],
            [.object(["role": .string("user"), "content": .array([])])],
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
