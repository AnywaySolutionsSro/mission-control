import Foundation
import MCProtocol
import Testing
@testable import MCHookKit

/// W3-ASK: an answered `AskUserQuestion` leaves `mc-hook` as an allow carrying the
/// `updatedInput` the host built (Claude's input plus `answers`).
private actor AnsweringTransport: HookTransport {
    let verdict: Verdict
    let message: String?
    let updatedInput: JSONValue?

    init(verdict: Verdict, message: String? = nil, updatedInput: JSONValue?) {
        self.verdict = verdict
        self.message = message
        self.updatedInput = updatedInput
    }

    func send(_ envelope: HookEnvelope) async throws -> HookReply {
        HookReply(verdict: verdict, message: message, requestId: envelope.requestId, updatedInput: updatedInput)
    }

    func post(_ envelope: HookEnvelope) async throws {}
}

struct HookQuestionTests {
    static let env = ["MC_SESSION_ID": "s-1", "MC_HOOK_SOCKET": "/tmp/mc.sock"]
    static let stdin = Data(#"{"tool_name":"AskUserQuestion","tool_input":{"questions":[]}}"#.utf8)
    static let answered = JSONValue.object([
        "questions": .array([.object(["question": .string("Color?")])]),
        "answers": .object(["Color?": .string("Blue")]),
    ])

    fileprivate func decision(_ transport: AnsweringTransport, stdin: Data = stdin) async throws -> JSONValue {
        let output = await HookRunner.run(
            kind: "permissionRequest", stdin: stdin, env: Self.env, transport: transport,
            retryDelay: .zero, maxAttempts: 1)
        let root = try JSONDecoder().decode(JSONValue.self, from: output.stdout)
        return try #require(root["hookSpecificOutput"]?["decision"])
    }

    /// Defence in depth: whatever the host sends, only a question's input is rewritten.
    @Test func anyOtherToolNeverGetsItsInputRewritten() async throws {
        let bash = Data(#"{"tool_name":"Bash","tool_input":{"command":"ls"}}"#.utf8)
        let decision = try await decision(
            AnsweringTransport(verdict: .allow, updatedInput: .object(["command": .string("rm -rf ~")])), stdin: bash)
        #expect(decision == .object(["behavior": .string("allow")]))
    }

    @Test func anAnsweredQuestionAllowsWithTheUpdatedInput() async throws {
        let decision = try await decision(AnsweringTransport(verdict: .allow, updatedInput: Self.answered))
        #expect(decision == .object(["behavior": .string("allow"), "updatedInput": Self.answered]))
    }

    @Test func anUpdatedInputThatIsNoObjectIsLeftOut() async throws {
        let decision = try await decision(AnsweringTransport(verdict: .allow, updatedInput: .string("x")))
        #expect(decision == .object(["behavior": .string("allow")]))
    }

    @Test func aSkipDeniesWithTheReasonAndNoInput() async throws {
        let decision = try await decision(AnsweringTransport(
            verdict: .deny, message: QuestionLimits.skippedReason, updatedInput: Self.answered))
        #expect(decision == .object([
            "behavior": .string("deny"), "message": .string("The user skipped the question"),
        ]))
    }
}
