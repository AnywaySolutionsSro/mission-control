import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// `ToolCall.summaryIsWhole`: each agent's mapper says whether a command's one-line summary is
/// the whole command. A multi-line command, one cut at the summary's length and one with
/// `$'…'` quoting are not, so the follow tools never read a status off part of a command.
@Suite struct CommandSummaryTests {
    static let long = "swift test --filter " + String(repeating: "x", count: 220) + " | tail -5"
    /// Every case: a command, and whether its summary is whole.
    static let cases: [(String, Bool)] = [
        ("swift test", true), ("  swift test  ", true), ("swift test\necho done", false), ("swift test\r\n", false),
        (long, false), ("swift test --filter $'a\\'b' | tail", false), ("swift  test", false),
    ]

    @Test func theRuleIsOneLineNoAnsiQuotingAndTheSameBytes() {
        #expect(CommandSummary.isWhole("swift test", summary: "swift test"))
        #expect(CommandSummary.isWhole("  swift test  ", summary: "swift test"))
        #expect(!CommandSummary.isWhole("swift test\necho done", summary: "swift test"))
        #expect(!CommandSummary.isWhole("swift test\u{2028}x", summary: "swift test x"))
        #expect(!CommandSummary.isWhole("x $'a\\'b'", summary: "x $'a\\'b'"))
        #expect(!CommandSummary.isWhole("swift  test", summary: "swift test"))
        #expect(!CommandSummary.isWhole(Self.long, summary: String(Self.long.prefix(200))))
    }

    private func json(_ object: Any) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }

    @Test func claudesStreamSaysWhetherABashSummaryIsWhole() throws {
        var mapper = MapperHarness.runningMapper()
        for (index, (command, whole)) in Self.cases.enumerated() {
            let events = mapper.map(MapperHarness.toolUse("toolu_c\(index)", input: try json(["command": command])), at: MapperHarness.t0)
            #expect(MapperHarness.toolCalls(events).first?.summaryIsWhole == whole, "\(command)")
        }
        // The result keeps the bit; other tools have none.
        let done = mapper.map(MapperHarness.toolResult("toolu_c0"), at: MapperHarness.t1)
        #expect(MapperHarness.toolCalls(done).first?.summaryIsWhole == true)
        let read = mapper.map(MapperHarness.toolUse("toolu_r", name: "Read", input: #"{"file_path":"/a"}"#), at: MapperHarness.t0)
        #expect(MapperHarness.toolCalls(read).first?.summaryIsWhole == nil)
        let bare = mapper.map(MapperHarness.toolUse("toolu_n", input: #"{"command":5}"#), at: MapperHarness.t0)
        #expect(MapperHarness.toolCalls(bare).first?.summaryIsWhole == false)
    }

    @Test func claudesTranscriptSaysWhetherABashSummaryIsWhole() {
        var parser = ClaudeTranscriptParser()
        for (index, (command, whole)) in Self.cases.enumerated() {
            let items = parser.consume(line: TranscriptLine.toolUse("toolu_t\(index)", name: "Bash", input: ["command": command], uuid: "a-\(index)"))
            #expect(items.compactMap(\.toolCall).first?.summaryIsWhole == whole, "\(command)")
        }
        let result = parser.consume(line: TranscriptLine.toolResult("toolu_t0"))
        #expect(result.compactMap(\.toolCall).first?.summaryIsWhole == true)
        let edit = parser.consume(line: TranscriptLine.toolUse("toolu_e", name: "Edit", input: ["file_path": "/a"], uuid: "a-e"))
        #expect(edit.compactMap(\.toolCall).first?.summaryIsWhole == nil)
    }

    @Test func codexsAppServerSaysWhetherACommandSummaryIsWhole() {
        var mapper = CodexMapping.mapperInTurn()
        for (index, (command, whole)) in Self.cases.enumerated() {
            let wrapped = command.contains("'") ? command : "/bin/zsh -lc '" + command + "'"
            let events = mapper.map(
                CodexMapping.completed(CodexMapping.command("k\(index)", status: "completed", ["command": .string(wrapped)])),
                at: CodexMapping.t0)
            #expect(events.compactMap(\.codexToolCall).first?.summaryIsWhole == whole, "\(command)")
        }
        // A finished call rebuilt with its output keeps the bit.
        _ = mapper.map(CodexMapping.started(CodexMapping.command("r1", ["command": "/bin/zsh -lc 'swift test'"])), at: CodexMapping.t0)
        let done = mapper.map(CodexMapping.completed(CodexMapping.command(
            "r1", status: "completed", ["command": "/bin/zsh -lc 'swift test'", "aggregatedOutput": "ok"])), at: CodexMapping.t1)
        #expect(done.compactMap(\.codexToolCall).last?.summaryIsWhole == true)
    }

    private func rollout(_ id: String, _ command: Any) throws -> Substring {
        let record: [String: Any] = [
            "timestamp": "2026-11-28T10:00:00.000Z", "type": "event_msg",
            "payload": ["type": "item_completed", "item": ["type": "CommandExecution", "id": id, "command": command, "status": "completed"]],
        ]
        return Substring(try json(record))
    }

    @Test func codexsRolloutSaysWhetherACommandSummaryIsWhole() throws {
        var parser = CodexRolloutParser()
        for (index, (command, whole)) in Self.cases.enumerated() {
            let items = parser.consume(line: try rollout("o\(index)", ["/bin/zsh", "-lc", command]))
            #expect(items.compactMap(\.toolCall).first?.summaryIsWhole == whole, "\(command)")
        }
        #expect(parser.consume(line: try rollout("s1", "swift test")).compactMap(\.toolCall).first?.summaryIsWhole == true)
        // Words joined by spaces lost their quoting: never whole.
        #expect(parser.consume(line: try rollout("w1", ["swift", "test"])).compactMap(\.toolCall).first?.summaryIsWhole == false)
    }
}
