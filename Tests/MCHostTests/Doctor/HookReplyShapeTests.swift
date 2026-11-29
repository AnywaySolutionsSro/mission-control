import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// The host's verdict on a hook's reply (spec §15.3), and the sample a test sends by default.
@Suite struct HookReplyShapeTests {
    typealias Shape = HookReplyShape

    @Test func codexGetsAVerdictOnItsReplyShape() {
        let sample = Shape.defaultSample(agent: .codex, event: "PostToolUse")
        #expect(Shape.verdict(stdout: sample, status: 0, agent: .codex, event: "PostToolUse")
            == "Codex expects one JSON reply object; this printed its input back.")
        #expect(Shape.verdict(stdout: "  \n", status: 0, agent: .codex, event: "Stop") == "It printed nothing: Codex reads that as no reply.")
        #expect(Shape.verdict(stdout: #"{"decision": "block"}"#, status: 0, agent: .codex, event: "Stop")
            == "It printed one JSON object, the reply shape Codex reads.")
        for other in ["ok", "[1]", #"{"a": 1}{"b": 2}"#] {
            #expect(Shape.verdict(stdout: other, status: 0, agent: .codex, event: "Stop")
                == "Codex expects one JSON reply object; this output is not one.")
        }
        #expect(Shape.verdict(stdout: "{}", status: 1, agent: .codex, event: "Stop")
            == "It exited with status 1, which Codex reports as a failed hook.")
    }

    @Test func claudeGetsItsOwnVerdicts() {
        let sample = Shape.defaultSample(agent: .claude, event: "PreToolUse")
        #expect(Shape.verdict(stdout: sample, status: 0, agent: .claude, event: "PreToolUse")
            == "It printed its input back; Claude Code reads a JSON object on stdout as the hook's reply.")
        #expect(Shape.verdict(stdout: "", status: 0, agent: .claude, event: "Stop") == "It printed nothing: Claude Code carries on.")
        #expect(Shape.verdict(stdout: "{}", status: 0, agent: .claude, event: "Stop")
            == "It printed one JSON object, which Claude Code reads as the hook's reply.")
        #expect(Shape.verdict(stdout: "hello", status: 0, agent: .claude, event: "Stop")
            == "The output is not JSON: Claude Code takes it as plain text.")
        #expect(Shape.verdict(stdout: "hello", status: 0, agent: .claude, event: "SessionStart")
            == "The output is not JSON: for this event Claude Code adds it to the model's context.")
        #expect(Shape.verdict(stdout: "", status: 2, agent: .claude, event: "PreToolUse")
            == "It exited with status 2: Claude Code blocks the step and shows the hook's stderr to the model.")
        #expect(Shape.verdict(stdout: "", status: 127, agent: .claude, event: "PreToolUse")
            == "It exited with status 127: Claude Code shows that as a hook error and carries on.")
    }

    @Test func aKilledHookOrAnUnknownAgentGetsNoShapeVerdict() {
        #expect(Shape.verdict(stdout: "{}", status: nil, agent: .codex, event: "Stop") == Shape.notFinished)
        #expect(Shape.verdict(stdout: "{}", status: 0, agent: .unknown, event: "Stop") == Shape.unknownAgent)
    }

    @Test func eachEventHasASampleOfItsOwnAndNothingReal() throws {
        let events = ["PreToolUse", "PermissionRequest", "PostToolUse", "PostToolUseFailure", "UserPromptSubmit", "Stop",
                      "SubagentStop", "SessionStart", "Notification", "SomethingNew"]
        for agent in [AgentKind.claude, .codex] {
            for event in events {
                let text = Shape.defaultSample(agent: agent, event: event)
                let json = try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
                #expect(json["hook_event_name"] == .string(event))
                #expect(json["session_id"] == .string(Shape.sampleSession))
                #expect((json["turn_id"] != nil) == (agent == .codex))
                #expect(text.utf8.count < DoctorProposalTools.maxSampleBytes)
                // Compact, keys in order: the same bytes every time.
                #expect(text == Shape.encode(json))
                // The doctor's own check takes it as it is.
                #expect(DoctorProposalTools.checkedSample(text) == text)
            }
        }
        let post = try JSONDecoder().decode(JSONValue.self, from: Data(Shape.defaultSample(agent: .codex, event: "PostToolUse").utf8))
        #expect(post["tool_name"] == .string("Bash") && post["tool_response"] != nil)
        let prompt = try JSONDecoder().decode(JSONValue.self, from: Data(Shape.defaultSample(agent: .claude, event: "UserPromptSubmit").utf8))
        #expect(prompt["prompt"] == .string("hello") && prompt["tool_name"] == nil)
        #expect(Shape.defaultSample(agent: .codex, event: "Stop")
            == #"{"cwd":"/tmp","hook_event_name":"Stop","session_id":"00000000-0000-4000-8000-000000000000","stop_hook_active":false,"turn_id":"turn-0"}"#)
    }

    @Test func outputIsReadAsWhatItIs() {
        #expect(Shape.output("") == .empty)
        #expect(Shape.output(#" {"hook_event_name": "Stop"} "#) == .echoedInput)
        #expect(Shape.output(#"{"continue": true}"#) == .object)
        #expect(Shape.output("null") == .other)
        #expect(Shape.output("{") == .other)
    }
}
