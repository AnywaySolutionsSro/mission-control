import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// The check a config file must pass, run on the file as it is.
@Suite struct ConfigValidityTests {
    static func data(_ text: String) -> Data { Data(text.utf8) }

    @Test func validityNamesTheProblemAndItsPlace() {
        #expect(ConfigValidity.problems(in: Self.data(#"{"hooks":{"Stopp":[]}}"#), target: .codexHooks) == ["unknown hook event \"Stopp\""])
        #expect(ConfigValidity.problems(in: Self.data("{\n  \"hooks\": {,}\n}"), target: .codexHooks) == ["invalid JSON (line 2, column 14)"])
        #expect(ConfigValidity.problems(in: Self.data("[]"), target: .claudeUserSettings) == ["the top level is not an object"])
        #expect(ConfigValidity.problems(in: Self.data(""), target: .claudeUserSettings) == ["invalid JSON"])
        let shapes = #"""
        {"hooks": {"Stop": {"a": 1}, "PreToolUse": [3, {"matcher": 1}, {"hooks": [4, {"type": 5}, {"type": "command"},
          {"type": "command", "command": "x", "timeout": "soon"}, {"type": "prompt"}, {"type": "command", "command": "ok", "timeout": 5}, {"command": "untyped"}, {}]}]}}
        """#
        #expect(ConfigValidity.problems(in: Self.data(shapes), target: .claudeProjectSettings) == [
            "hooks.PreToolUse[0] is not an object",
            "hooks.PreToolUse[1].matcher is not a string",
            "hooks.PreToolUse[1].hooks is not a list",
            "hooks.PreToolUse[2].hooks[0] is not an object",
            "hooks.PreToolUse[2].hooks[1].type is not a string",
            "hooks.PreToolUse[2].hooks[2].command is not a string",
            "hooks.PreToolUse[2].hooks[3].timeout is not a number",
            "hooks.PreToolUse[2].hooks[7].command is not a string",
            "hooks.Stop is not a list",
        ])
        #expect(ConfigValidity.problems(in: Self.data(#"{"hooks": 3}"#), target: .codexHooks) == ["hooks is not an object"])
        #expect(ConfigValidity.problems(in: Self.data(#"{"model": "opus"}"#), target: .claudeUserSettings).isEmpty)
        #expect(ConfigValidity.problems(in: Self.data(#"{"hooks": {"SessionStart": []}}"#), target: .claudeProjectLocalSettings).isEmpty)
    }

    @Test func eachAgentHasItsOwnEvents() {
        #expect(ConfigValidity.knownHookEvents[.codex] == ["SessionStart", "PreToolUse", "PermissionRequest", "PostToolUse", "UserPromptSubmit", "Stop"])
        #expect(ConfigValidity.knownHookEvents[.claude]?.isSuperset(of: ["PreToolUse", "PostToolUse", "Stop", "SubagentStop", "SessionStart", "SessionEnd", "Notification", "UserPromptSubmit", "PreCompact"]) == true)
        #expect(ConfigValidity.knownHookEvents[.unknown] == nil)
        // SubagentStop is Claude's: Codex does not know it.
        let hooks = Self.data(#"{"hooks":{"SubagentStop":[]}}"#)
        #expect(ConfigValidity.problems(in: hooks, target: .claudeUserSettings).isEmpty)
        #expect(ConfigValidity.problems(in: hooks, target: .codexHooks) == ["unknown hook event \"SubagentStop\""])
    }

    @Test func mcpAndTomlFilesAreCheckedToo() {
        let mcp = #"{"mcpServers": {"ok": {"command": "npx"}, "web": {"url": "https://example.com"}, "none": {}, "bad": 3, "both": {"command": 1, "url": 2}}}"#
        #expect(ConfigValidity.problems(in: Self.data(mcp), target: .projectMcp) == [
            "mcpServers.bad is not an object", "mcpServers.both has no command or url", "mcpServers.none has no command or url",
        ])
        #expect(ConfigValidity.problems(in: Self.data(#"{"mcpServers": []}"#), target: .projectMcp) == ["mcpServers is not an object"])
        #expect(ConfigValidity.problems(in: Self.data("{}"), target: .projectMcp).isEmpty)
        #expect(ConfigValidity.problems(in: Self.data("model = \"x\"\n[t]\nk = [\n 1,\n]\n"), target: .codexConfig).isEmpty)
        #expect(ConfigValidity.problems(in: Self.data("model = \"x\"\njunk FAKEJUNK\n[bad\n"), target: .codexConfig) == [
            "line 2 is not a table, a key or a comment", "line 3 is not a table, a key or a comment",
        ])
        #expect(ConfigValidity.problems(in: Data([0xFF, 0xFE]), target: .codexConfig) == ["the file is not UTF-8 text"])
    }

    @Test func hostileNamesAreCleanedAndTheListIsCapped() {
        let name = "Ev\u{1B}[31m\u{202E}il" + String(repeating: "x", count: 300)
        let one = ConfigValidity.problems(in: Self.data("{\"hooks\": {\"\(name)\": []}}"), target: .codexHooks)
        #expect(one.count == 1 && one[0].utf8.count <= ConfigValidity.maxProblemBytes && !one[0].contains("\u{1B}") && !one[0].contains("\u{202E}"))
        let token = ConfigValidity.problems(in: Self.data(#"{"hooks": {"ghp_FAKE0123456789abcdefghij0123456789": []}}"#), target: .codexHooks)
        expectNoSecret(token.joined())
        let many = (0..<200).map { "\"E\($0)\": []" }.joined(separator: ",")
        let capped = ConfigValidity.problems(in: Self.data("{\"hooks\": {\(many)}}"), target: .codexHooks)
        #expect(capped.count == ConfigValidity.maxProblems + 1 && capped.last == "… 150 more problems")
    }
}
