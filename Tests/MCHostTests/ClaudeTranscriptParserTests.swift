import Foundation
import MCProtocol
import Testing
@testable import MCHost

private typealias Line = TranscriptLine

private func parse(_ lines: Substring..., maxLineBytes: Int = 4 << 20) -> [TimelineItem] {
    var parser = ClaudeTranscriptParser(maxLineBytes: maxLineBytes)
    return lines.flatMap { parser.consume(line: $0) }
}

@Suite struct ClaudeTranscriptFixtureTests {
    @Test func normalSessionKeepsPromptsAndReplies() throws {
        let items = try TranscriptFixtures.items("normal")
        #expect(items.map(\.id) == ["u-1", "a-2", "u-2", "a-3"])
        #expect(items[0].kind == .userMessage(text: "Explain the build script."))
        #expect(items[1].kind == .assistantText(text: "The **build** script compiles the package.\n\nIt then runs the tests."))
        #expect(items[2].kind == .userMessage(text: "Thanks!\nAnd the release?"))
        #expect(items[3].kind == .assistantText(text: "Releases are tagged."))
        let expected = try Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse("2026-11-28T10:00:01.250Z")
        #expect(items[0].at == expected)
    }

    @Test func toolCallsStartRunningAndFinish() throws {
        let items = try TranscriptFixtures.items("tools")
        let firsts = Dictionary(items.compactMap { item in item.toolCall.map { (item.id, $0) } }) { first, _ in first }
        #expect(firsts.values.allSatisfy { $0.status == .running })
        let calls = Dictionary(uniqueKeysWithValues: TranscriptFixtures.timeline(items).compactMap { item in
            item.toolCall.map { (item.id, $0) }
        })
        #expect(calls.count == 9)

        let bash = try #require(calls["toolu_bash1"])
        #expect(bash.name == "Bash")
        #expect(bash.summary == "swift test")
        #expect(bash.status == .failed)
        #expect(bash.detail == "FAIL testExample\ndone")
        #expect(bash.durationMs == 2400)
        #expect(bash.filePath == nil && bash.linesAdded == nil)

        let edit = try #require(calls["toolu_edit1"])
        #expect(edit.status == .succeeded)
        #expect(edit.summary == "/tmp/example-project/Sources/A.swift")
        #expect(edit.filePath == "/tmp/example-project/Sources/A.swift")
        #expect(edit.linesAdded == 2 && edit.linesRemoved == 2)
        #expect(edit.durationMs == 120)
        #expect(edit.detail == "The file has been updated.")

        let write = try #require(calls["toolu_write1"])
        #expect(write.linesAdded == 3 && write.linesRemoved == 0)

        let read = try #require(calls["toolu_read1"])
        #expect(read.detail == "[image]")
        #expect(read.linesAdded == nil)

        #expect(calls["toolu_bash2"]?.detail == "line one\nline two")
        #expect(calls["toolu_bash2"]?.status == .succeeded)
        #expect(calls["toolu_mcp1"]?.summary == "github · create_issue")
        #expect(calls["toolu_mcp1"]?.detail == "Created issue 1")
        #expect(calls["toolu_fetch1"]?.summary == "example.com/docs/page")
        #expect(calls["toolu_fetch1"]?.detail == "Request failed with status 404")
        #expect(calls["toolu_fetch1"]?.status == .failed)
        #expect(calls["toolu_agent1"]?.summary == "Survey the tests")
        #expect(calls["toolu_search1"]?.summary == "swift testing traits")
        #expect(calls["toolu_search1"]?.status == .running)
        #expect(items.last?.kind == .assistantText(text: "All fixed."))
    }

    @Test func todoAndTaskUpdatesReplaceThePlan() throws {
        let items = try TranscriptFixtures.items("todos")
        #expect(items.map(\.id) == ["u-1", "plan", "plan", "plan", "plan"])
        #expect(items[1].steps == [
            PlanStep(title: "Reading the code", state: .active), PlanStep(title: "Write tests", state: .pending),
        ])
        #expect(items[2].steps == [
            PlanStep(title: "Read the code", state: .done), PlanStep(title: "Writing tests", state: .active),
        ])
        #expect(items[3].steps == [PlanStep(title: "Ship it", state: .pending)])
        #expect(items[4].steps == [PlanStep(title: "Shipping it", state: .active)])
    }

    @Test func interruptsBecomeAMarker() throws {
        let items = TranscriptFixtures.timeline(try TranscriptFixtures.items("interrupts"))
        #expect(items.map(\.id) == ["u-1", "a-1", "u-2", "u-3", "toolu_slow", "u-5"])
        #expect(items[1].text == "Once upon a")
        #expect(items[2].kind == .assistantText(text: ClaudeTranscriptParser.interruptText))
        #expect(items[4].toolCall?.status == .failed)
        #expect(items[5].kind == .assistantText(text: "Interrupted by you"))
    }

    @Test func sidechainRecordsAreSkipped() throws {
        #expect(try TranscriptFixtures.items("sidechain").map(\.id) == ["u-1", "a-1"])
    }

    @Test func metaInjectedAndCommandRecordsAreHidden() throws {
        let items = try TranscriptFixtures.items("meta")
        #expect(items.map(\.id) == ["u-7", "u-8", "u-9"])
        #expect(items.map(\.text) == ["Queued while busy", "[image]", "Look at [Image #1]"])
    }

    @Test func malformedLinesAreSkipped() throws {
        let items = try TranscriptFixtures.items("malformed")
        #expect(items.map(\.id) == ["u-7"])
    }

    @Test func olderVersionRecordsStillParse() throws {
        let items = TranscriptFixtures.timeline(try TranscriptFixtures.items("legacy"))
        #expect(items.map(\.id) == ["u-1", "a-1:0", "toolu_grep1", "toolu_me1", "toolu_task1", "toolu_ls1"])
        #expect(items[1].text == "I'll search first.")
        #expect(items[2].toolCall?.summary == "helper\\(")
        #expect(items[2].toolCall?.durationMs == 1000)
        #expect(items[3].toolCall?.linesAdded == 1 && items[3].toolCall?.linesRemoved == 1)
        #expect(items[4].toolCall?.summary == "Check callers")
        #expect(items[5].toolCall?.summary == "/tmp/example-project")
    }
}

@Suite struct ClaudeTranscriptParserRecordTests {
    @Test func linesOverTheLimitAreSkipped() {
        let line = Line.record("user", content: "hello")
        #expect(parse(line, maxLineBytes: line.utf8.count - 1).isEmpty)
        #expect(parse(line, maxLineBytes: line.utf8.count).count == 1)
    }

    @Test func recordsNeedTypeUuidTimestampAndMessage() {
        #expect(parse(Line.record("system", content: "x")).isEmpty)
        #expect(parse(Line.json(["type": "user", "uuid": "u", "timestamp": Line.at, "message": "x"])).isEmpty)
        #expect(parse(Line.record("user", content: "x", extra: ["isSidechain": true])).isEmpty)
        #expect(parse(Line.record("user", uuid: "has space", content: "x")).isEmpty)
        #expect(parse(Line.record("user", at: "not a date", content: "x")).isEmpty)
        #expect(parse("{\"type\":\"user\",\"uuid\":\"u\" broken").isEmpty)
    }

    @Test func assistantStringContentIsOneTextItem() {
        let items = parse(Line.record("assistant", uuid: "a-9", content: "plain reply"))
        #expect(items == [TimelineItem(id: "a-9", at: items[0].at, kind: .assistantText(text: "plain reply"))])
    }

    @Test func severalBlocksGetIndexedIds() {
        let items = parse(Line.record("assistant", uuid: "a-1", content: [
            ["type": "thinking", "thinking": ""], ["type": "text", "text": "one"], "junk",
            ["type": "redacted_thinking"], ["type": "text", "text": "two"],
        ]))
        #expect(items.map(\.id) == ["a-1:1", "a-1:4"])
    }

    @Test func textThatSanitizesToNothingIsDropped() {
        #expect(parse(Line.record("assistant", content: "\u{200B}\u{1B}[0m ")).isEmpty)
        #expect(parse(Line.record("user", content: "\u{202E}")).isEmpty)
    }

    @Test func toolInputThatIsNotAnObjectIsEmpty() {
        let call = parse(Line.toolUse("toolu_1", name: "Bash", input: "rm -rf /")).first?.toolCall
        #expect(call?.summary == "Bash")
    }

    @Test func repeatedToolUseIdIsTrackedOnce() {
        let items = parse(
            Line.toolUse("toolu_1", name: "Bash", input: ["command": "a"]),
            Line.toolUse("toolu_1", name: "Bash", input: ["command": "b"]),
            Line.toolResult("toolu_1"),
            Line.toolResult("toolu_1")
        )
        #expect(items.count == 3)
        #expect(items[2].toolCall?.summary == "b")
    }

    @Test func pendingCallsAreBounded() {
        var parser = ClaudeTranscriptParser()
        for index in 0..<ClaudeTranscriptParser.maxPendingCalls {
            _ = parser.consume(line: Line.toolUse("toolu_\(index)", name: "Bash"))
        }
        // The call pushed out is reported failed instead of staying running (R2 M-6).
        let pushed = parser.consume(line: Line.toolUse("toolu_last", name: "Bash"))
        #expect(pushed.map(\.id) == ["toolu_0", "toolu_last"])
        #expect(pushed.first?.toolCall?.status == .failed)
        #expect(pushed.first?.toolCall?.detail == ClaudeTranscriptParser.unfinishedDetail)
        #expect(parser.consume(line: Line.toolResult("toolu_0")).isEmpty)
        #expect(parser.consume(line: Line.toolResult("toolu_1")).count == 1)
    }

    @Test func callsStillRunningWhenTheTurnEndsDidNotFinish() {
        var parser = ClaudeTranscriptParser()
        _ = parser.consume(line: Line.toolUse("toolu_1", name: "Bash"))
        _ = parser.consume(line: Line.toolUse("toolu_t", name: "TodoWrite", input: ["todos": []]))
        let sidechain = Line.json(["type": "system", "subtype": "turn_duration", "isSidechain": true])
        #expect(parser.consume(line: sidechain).isEmpty)
        #expect(parser.consume(line: Line.json(["type": "system", "subtype": "compact_boundary"])).isEmpty)
        let ended = parser.consume(line: Line.json(["type": "system", "subtype": "turn_duration", "durationMs": 5]))
        #expect(ended.map(\.id) == ["toolu_1"])
        #expect(ended.first?.toolCall?.status == .failed)
        // A late result for it changes nothing more.
        #expect(parser.consume(line: Line.toolResult("toolu_1")).isEmpty)
        #expect(parser.consume(line: Line.json(["type": "system", "subtype": "turn_duration"])).isEmpty)
        #expect(parser.consume(line: "{\"type\":\"system\",").isEmpty)
    }

    @Test func aPlanCallPushedOutReportsNothing() {
        var parser = ClaudeTranscriptParser()
        _ = parser.consume(line: Line.toolUse("toolu_plan", name: "TaskCreate", input: ["subject": "a"]))
        for index in 1..<ClaudeTranscriptParser.maxPendingCalls {
            _ = parser.consume(line: Line.toolUse("toolu_\(index)", name: "Read", input: ["file_path": "/a"]))
        }
        #expect(parser.consume(line: Line.toolUse("toolu_t", name: "TaskCreate", input: ["subject": "b"])).isEmpty)
        #expect(parser.consume(line: Line.toolUse("toolu_s", name: "TodoWrite", input: ["todos": []])).map(\.id)
            == ["toolu_1", ClaudeTranscriptParser.planItemId])
    }

    @Test func resultBeforeItsCallTookNoTime() {
        let items = parse(
            Line.toolUse("toolu_1", name: "Read", input: ["file_path": "/a"], at: "2026-11-28T10:00:05.000Z"),
            Line.toolResult("toolu_1", at: "2026-11-28T10:00:01.000Z")
        )
        #expect(items[1].toolCall?.durationMs == 0)
        #expect(items[1].at == items[0].at)
    }

    @Test func resultsWithBadOrUnknownIdsAreDropped() {
        #expect(parse(Line.toolResult("bad id")).isEmpty)
        #expect(parse(Line.toolResult("toolu_unknown")).isEmpty)
    }

    @Test func failedEditCountsNoLines() {
        let patch: [String: Any] = ["structuredPatch": [["lines": ["+a"]]]]
        let items = parse(
            Line.toolUse("toolu_1", name: "Edit", input: ["file_path": "/a"]),
            Line.toolResult("toolu_1", isError: true, toolUseResult: patch)
        )
        #expect(items[1].toolCall?.linesAdded == nil)
    }

    @Test func userPromptFromBlocksAndSources() {
        let blocks = parse(Line.record("user", content: [["type": "text", "text": "a"], ["type": "text", "text": "b"]]))
        #expect(blocks.first?.text == "a\nb")
        #expect(parse(Line.record("user", content: "x", extra: ["origin": ["kind": "coordinator"]])).isEmpty)
        #expect(parse(Line.record("user", content: "x", extra: ["origin": ["kind": 1]])).isEmpty)
        #expect(parse(Line.record("user", content: "x", extra: ["origin": ["body": "y"]])).count == 1)
        #expect(parse(Line.record("user", content: "x", extra: ["promptSource": 3])).isEmpty)
        #expect(parse(Line.record("user", content: "x", extra: ["promptSource": "suggestion_accepted"])).count == 1)
        #expect(parse(Line.record("user", content: [["type": "tool_reference"]])).isEmpty)
        #expect(parse(Line.record("user", content: "  <system-reminder>x</system-reminder>")).isEmpty)
    }

    @Test func interruptMarkerWithSpacesStillCounts() {
        let items = parse(Line.record("user", content: " [Request interrupted by user]\n"))
        #expect(items.first?.text == ClaudeTranscriptParser.interruptText)
    }

    @Test func textIsBoundedOnTheHost() throws {
        let huge = String(repeating: "a", count: 3_000_000)
        let reply = try #require(parse(Line.record("assistant", content: huge)).first?.text)
        #expect(reply.utf8.count <= ClaudeTranscriptParser.maxAssistantTextBytes)
        let prompt = try #require(parse(Line.record("user", content: huge)).first?.text)
        #expect(prompt.utf8.count <= ClaudeTranscriptParser.maxUserTextBytes)
        let items = parse(Line.toolUse("toolu_1", name: "Bash", input: ["command": huge]), Line.toolResult("toolu_1", content: huge))
        let call = try #require(items.last?.toolCall)
        #expect(call.summary.count <= ClaudeToolSummary.maxSummaryLength)
        #expect(try #require(call.detail).utf8.count <= ClaudeToolResult.maxDetailBytes)
    }
}

@Suite struct ClaudeTranscriptHostileInputTests {
    @Test func bidiAndControlCharactersAreRemoved() {
        let items = parse(
            Line.record("assistant", content: "safe\u{202E}txt.exe\u{1}\u{7F}\u{1B}]8;;http://x\u{7}link"),
            Line.toolUse("toolu_1", name: "Bash\u{202E}", input: ["command": "ls\u{2066} -la\u{1B}[2J"])
        )
        #expect(items[0].text == "safetxt.exelink")
        #expect(items[1].toolCall?.name == "Bash")
        #expect(items[1].toolCall?.summary == "Bash")
    }

    @Test func invalidUTF8IsRepairedNotFatal() {
        var bytes = Array(Line.record("user", content: "before-after").utf8)
        let dash = try! #require(bytes.firstIndex(of: UInt8(ascii: "-")))
        bytes[dash] = 0xFF
        let line = Substring(String(decoding: bytes, as: UTF8.self))
        #expect(parse(line).first?.text == "before\u{FFFD}after")
    }

    @Test func wrongTypesEverywhereAreTolerated() {
        let items = parse(
            Line.json(["type": "assistant", "uuid": "a", "timestamp": 5, "message": ["content": "x"]]),
            Line.json(["type": "assistant", "uuid": "a", "timestamp": Line.at, "message": ["content": ["type": "text"]]]),
            Line.record("assistant", content: [["type": 1, "text": "x"], ["type": "tool_use", "id": 5, "name": "Bash"]]),
            Line.record("user", content: [["type": "tool_result", "tool_use_id": ["x"]]]),
            Line.record("user", content: 12),
            Line.record("user", content: "x", extra: ["isMeta": "yes", "isSidechain": "no"])
        )
        #expect(items.map(\.text) == ["x"])
    }

    @Test func threeMegabyteLineParsesWithinBounds() throws {
        let blob = String(repeating: "QUJD", count: 375_000)
        let line = Line.toolResult("toolu_1", content: [["type": "image", "source": ["data": blob]], ["type": "text", "text": blob]])
        #expect(line.utf8.count > 3_000_000)
        let items = parse(Line.toolUse("toolu_1", name: "Read", input: ["file_path": "/x.png"]), line)
        let detail = try #require(items.last?.toolCall?.detail)
        #expect(detail.hasPrefix("[image]\nQUJD"))
        #expect(detail.utf8.count <= ClaudeToolResult.maxDetailBytes)
    }

    @Test func deeplyNestedJSONDoesNotCrash() {
        let nested = String(repeating: "[", count: 100_000) + String(repeating: "]", count: 100_000)
        let line = Substring("{\"type\":\"user\",\"uuid\":\"u\",\"timestamp\":\"\(Line.at)\",\"x\":\(nested),\"message\":{\"content\":\"hi\"}}")
        let items = parse(line)
        #expect(items.count <= 1)
    }

    @Test func linesWithNoTypeOrHeavyTypesAreDroppedUndecoded() {
        #expect(parse("").isEmpty)
        #expect(parse("   ").isEmpty)
        #expect(parse(Line.json(["type": "api-request-blob", "message": ["content": "x"], "uuid": "u", "timestamp": Line.at])).isEmpty)
        #expect(parse(Line.json(["type": "summary", "summary": "x"])).isEmpty)
    }
}

/// Live: a message typed while Claude worked stayed "Queued" forever; Claude Code records it
/// as a `queued_command` attachment (shape from Claude Code 2.1.332), never a `user` record.
@Suite struct ClaudeQueuedPromptTests {
    static func attachment(_ fields: String, uuid: String = "q-1", sidechain: Bool = false) -> Substring {
        Substring(#"{"parentUuid":"p","isSidechain":\#(sidechain),"attachment":{"type":"queued_command",\#(fields)},"type":"attachment","uuid":"\#(uuid)","timestamp":"2026-11-28T15:34:19.121Z","rendered":[{"content":"<system-reminder>x</system-reminder>"}]}"#)
    }

    @Test func aMessageAbsorbedMidTurnIsTheUsersMessage() throws {
        let items = parse(
            Self.attachment(#""prompt":"Then I can manually disable","commandMode":"prompt","origin":{"kind":"human"},"humanTurn":true"#),
            #"{"type":"queue-operation","operation":"remove","content":"Then I can manually disable"}"#,
            Self.attachment(#""prompt":[{"type":"text","text":"block form"}]"#, uuid: "q-2"))
        #expect(items.map(\.id) == ["q-1", "q-2"])
        #expect(items[0].kind == .userMessage(text: "Then I can manually disable"))
        #expect(items[1].kind == .userMessage(text: "block form"))
        let expected = try Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse("2026-11-28T15:34:19.121Z")
        #expect(items[0].at == expected)
    }

    @Test func otherAttachmentsAndNonHumanOrHiddenOnesAreSkipped() {
        let items = parse(
            #"{"type":"attachment","uuid":"x","timestamp":"2026-11-28T15:34:19.121Z","attachment":{"type":"file","prompt":"no"}}"#,
            #"{"type":"attachment","uuid":"y","timestamp":"2026-11-28T15:34:19.121Z","attachment":{"type":"todo","note":"\"queued_command\""}}"#,
            Self.attachment(#""prompt":"bash","commandMode":"bash""#),
            Self.attachment(#""prompt":"auto","origin":{"kind":"task-notification"}"#),
            Self.attachment(#""prompt":"<command-name>/clear</command-name>""#),
            Self.attachment(#""prompt":"   ""#),
            Self.attachment(#""prompt":"side""#, sidechain: true),
            Self.attachment(#""prompt":"no time""#).replacingOccurrences(of: #""timestamp""#, with: #""t""#)[...],
            Self.attachment(#""prompt":"no id""#).replacingOccurrences(of: #""uuid""#, with: #""u""#)[...],
            Self.attachment(#""prompt":42"#),
            #"{"type":"attachment","attachment":"queued_command"}"#,
            "{\"type\":\"attachment\",\"queued_command\" broken")
        #expect(items.isEmpty)
    }
}
