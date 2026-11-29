import Foundation
import MCProtocol
import Testing
@testable import MCHost

private func fixtureLines(_ name: String) throws -> [Substring] {
    let url = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/codex-rollout-\(name).jsonl")
    let text = try String(contentsOf: url, encoding: .utf8)
    return text.split(separator: "\n", omittingEmptySubsequences: false)
}

private func parse(_ lines: [Substring], parser: CodexRolloutParser = CodexRolloutParser()) -> [TimelineItem] {
    var parser = parser
    return lines.flatMap { parser.consume(line: $0) }
}

private func parseFixture(_ name: String) throws -> [TimelineItem] {
    parse(try fixtureLines(name))
}

private func call(_ item: TimelineItem) -> ToolCall? {
    guard case .toolCall(let call) = item.kind else { return nil }
    return call
}

private func text(_ item: TimelineItem) -> String? {
    switch item.kind {
    case .userMessage(let text), .assistantText(let text): return text
    default: return nil
    }
}

private func date(_ second: Int) -> Date {
    Date(timeIntervalSince1970: 1_795_860_000 + TimeInterval(second))
}

/// A rollout line holding one completed item.
private func itemLine(_ item: [String: Any], timestamp: String? = "2026-11-28T10:00:00.000Z") -> Substring {
    var record: [String: Any] = ["type": "event_msg", "payload": ["type": "item_completed", "item": item]]
    if let timestamp { record["timestamp"] = timestamp }
    let data = try! JSONSerialization.data(withJSONObject: record)
    return Substring(String(decoding: data, as: UTF8.self))
}

private func assertBounded(_ item: TimelineItem) {
    #expect(item.id.utf8.count <= CodexText.identifierBytes)
    switch item.kind {
    case .userMessage(let text): #expect(text.utf8.count <= CodexText.userBytes)
    case .assistantText(let text): #expect(text.utf8.count <= CodexText.assistantBytes)
    case .toolCall(let call):
        #expect(call.summary.count <= CodexText.summaryLength)
        #expect(call.summary.utf8.count <= CodexText.summaryLength * 4)
        #expect((call.detail?.utf8.count ?? 0) <= CodexText.detailBytes)
        #expect(call.name.utf8.count <= (CodexText.nameLength * 4) * 2 + 8)
        #expect((call.filePath?.utf8.count ?? 0) <= CodexText.pathLength * 4)
        #expect(call.toolUseId.utf8.count <= CodexText.identifierBytes)
    default: Issue.record("unexpected kind \(item.kind)")
    }
}

@Suite struct CodexRolloutFixtureTests {
    @Test func normalSessionMapsMessagesAndCommands() throws {
        let items = try parseFixture("normal")
        #expect(items.map(\.id) == ["item-user-1", "item-agent-1", "item-cmd-1", "item-agent-3"])
        #expect(items[0].kind == .userMessage(text: "List the files\nin this folder"))
        #expect(items[0].at == date(2))
        #expect(items[1].kind == .assistantText(text: "I'll list them."))
        #expect(items[3].kind == .assistantText(text: "There is **one** file:\n\n    README.md"))
        #expect(call(items[2]) == ToolCall(
            toolUseId: "item-cmd-1", name: "Shell", summary: "ls -la",
            detail: "total 0\n  README.md\n", status: .succeeded, durationMs: 42, summaryIsWhole: true
        ))
        #expect(items[2].at == date(5))
    }

    @Test func commandStatusesSummariesAndOutput() throws {
        let items = try parseFixture("command-failures")
        #expect(items.map(\.id) == [
            "cmd-exit-1", "cmd-status-failed", "cmd-long", "cmd-plain-array", "cmd-no-command",
            "turn-9#7", "codex#8",
        ])
        let calls = items.compactMap(call)
        #expect(calls[0] == ToolCall(toolUseId: "cmd-exit-1", name: "Shell", summary: "false", status: .failed, durationMs: 1000, summaryIsWhole: true))
        #expect(calls[1].summary == "make test")
        #expect(calls[1].status == .failed)
        #expect(calls[1].detail == "error: build failed\n\tat step 2\n")
        #expect(calls[1].durationMs == 750)
        #expect(calls[2].summary == "cat big.log")
        #expect(calls[2].status == .succeeded)
        let detail = try #require(calls[2].detail)
        #expect(detail.utf8.count <= CodexText.detailBytes)
        #expect(detail.hasPrefix("line 00000 red text\nline 00001 red text\n"))
        #expect(detail.hasSuffix("…"))
        #expect(!detail.unicodeScalars.contains("\u{1B}"))
        #expect(calls[3].summary == "git status --short")
        #expect(calls[3].detail == nil)
        #expect(calls[4].summary == "command")
        #expect(calls[4].status == .failed)
        #expect(calls[5].summary == "echo no id")
        items.forEach(assertBounded)
    }

    @Test func fileChangesOnePerPathWithDiffCounts() throws {
        let items = try parseFixture("file-changes")
        let root = "/private/tmp/project/"
        #expect(items.map(\.id) == [
            "fc-1#\(root)NEW.md", "fc-1#\(root)notes.txt", "fc-1#\(root)old.txt", "fc-1#\(root)src/main.swift",
            "fc-2#\(root)gone.bin", "fc-2#\(root)odd", "fc-3#\(root)plain.txt",
        ])
        let calls = items.compactMap(call)
        #expect(calls.allSatisfy { $0.name == "Edit" })
        #expect(calls[0] == ToolCall(
            toolUseId: "fc-1#\(root)NEW.md", name: "Edit", summary: "\(root)NEW.md",
            detail: "# New\n\nhello\n", status: .succeeded, durationMs: 60,
            filePath: "\(root)NEW.md", linesAdded: 3, linesRemoved: 0
        ))
        #expect(calls[1].summary == "\(root)notes.txt → \(root)docs/notes.txt")
        #expect(calls[1].filePath == "\(root)notes.txt")
        #expect(calls[1].linesAdded == 1 && calls[1].linesRemoved == 1)
        #expect(calls[2].linesAdded == 0 && calls[2].linesRemoved == 2)
        #expect(calls[3].linesAdded == 3 && calls[3].linesRemoved == 2)
        #expect(calls[3].detail?.hasPrefix("@@ -1,3 +1,4 @@\n line one\n-line two") == true)
        #expect(calls[4].status == .failed)
        #expect(calls[4].linesAdded == 0 && calls[4].linesRemoved == 0 && calls[4].detail == nil)
        #expect(calls[5].linesAdded == nil && calls[5].linesRemoved == nil)
        #expect(calls[6].linesAdded == 2 && calls[6].linesRemoved == 1)
    }

    @Test func mcpCallsAndWebSearches() throws {
        let items = try parseFixture("mcp-websearch")
        #expect(items.map(\.id) == ["mcp-1", "mcp-2", "mcp-3", "mcp-4", "mcp-5", "web-1", "web-2", "web-3"])
        let calls = items.compactMap(call)
        #expect(calls[0] == ToolCall(
            toolUseId: "mcp-1", name: "docs · search", summary: #"{"limit":3,"query":"swift testing"}"#,
            detail: "Result one\nResult two", status: .succeeded, durationMs: 2000
        ))
        #expect(calls[1].status == .failed)
        #expect(calls[1].detail == #"{"content":[],"isError":true,"structuredContent":{"rows":1}}"#)
        #expect(calls[1].durationMs == 30)
        #expect(calls[2].summary == "query")
        #expect(calls[2].detail == "connection refused")
        #expect(calls[2].status == .failed)
        #expect(calls[3].name == "mcp · tool")
        #expect(calls[3].summary == "tool")
        #expect(calls[3].detail == #"{"code":-1}"#)
        #expect(calls[4] == ToolCall(toolUseId: "mcp-5", name: "fs · read", summary: "read", status: .succeeded))
        #expect(calls[5] == ToolCall(
            toolUseId: "web-1", name: "WebSearch", summary: "codex rollout format",
            detail: "Docs — https://example.com/docs\nhttps://example.com/b", status: .succeeded
        ))
        #expect(calls[6].summary == "swift 6 concurrency")
        #expect(calls[6].detail == nil)
        #expect(calls[7].summary == "web search")
    }

    @Test func malformedLinesAreSkipped() throws {
        let items = try parseFixture("malformed")
        #expect(items.map(\.id) == ["ok-after-junk", "weird-duration"])
        #expect(items[0].kind == .assistantText(text: "still here"))
        #expect(items[0].at == Date(timeIntervalSince1970: 1_764_324_000))
        #expect(call(items[1])?.durationMs == nil)
        #expect(items[1].at == Date(timeIntervalSince1970: 1_764_324_000))
    }

    @Test func legacySessionsReadTextEventsUntilATypedItem() throws {
        let items = try parseFixture("legacy")
        #expect(items == [
            TimelineItem(id: "codex-line-2", at: date(1), kind: .userMessage(text: "Hello there")),
            TimelineItem(id: "codex-line-3", at: date(2), kind: .assistantText(text: "Hi! How can I help?")),
        ])
    }

    @Test func idsAreStableAcrossParses() throws {
        for name in ["normal", "command-failures", "file-changes", "mcp-websearch", "malformed", "legacy"] {
            #expect(try parseFixture(name) == parseFixture(name))
        }
    }
}

@Suite struct CodexRolloutParserTests {
    private let legacyUser = Substring(#"{"type":"event_msg","payload":{"type":"user_message","message":"hi"}}"#)

    @Test func legacyEventsNeedALegacyHeader() {
        #expect(parse([legacyUser]).isEmpty)
        let explicit = Substring(#"{"type":"session_meta","payload":{"history_mode":"legacy"}}"#)
        #expect(parse([explicit, legacyUser]).count == 1)
        let paginated = Substring(#"{"type":"session_meta","payload":{"history_mode":"paginated"}}"#)
        #expect(parse([explicit, paginated, legacyUser]).isEmpty)
        #expect(parse([Substring(#"{"type":"session_meta"}"#), legacyUser]).isEmpty)
    }

    @Test func markedLinesOfOtherTypesAndEmptyItemsMapToNothing() {
        let other = Substring(#"{"type":"event_msg","payload":{"type":"task_complete","last_agent_message":"item_completed"}}"#)
        let items = parse([
            other,
            itemLine(["type": "AgentMessage", "id": "empty"]),
            itemLine(["type": "FileChange", "id": "nodiff", "changes": ["/p": ["type": "update"]]]),
        ])
        #expect(items.count == 1)
        #expect(call(items[0])?.linesAdded == 0)
        #expect(call(items[0])?.linesRemoved == 0)
    }

    @Test func oversizeLinesAreSkipped() {
        let line = itemLine(["type": "AgentMessage", "id": "a", "content": [["text": "hello"]]])
        #expect(parse([line], parser: CodexRolloutParser(maxLineBytes: line.utf8.count)).count == 1)
        #expect(parse([line], parser: CodexRolloutParser(maxLineBytes: line.utf8.count - 1)).isEmpty)
        let huge = itemLine(["type": "AgentMessage", "id": "h", "content": [["text": String(repeating: "x", count: 5 << 20)]]])
        #expect(parse([huge]).isEmpty)
    }

    @Test func linesWithoutAMarkerAreNotDecoded() {
        let unmarked = Substring(#"{"type":"event_msg","payload":{"type":"item_done","item":{"type":"AgentMessage","id":"x","content":[{"text":"hi"}]}}}"#)
        #expect(parse([unmarked]).isEmpty)
    }

    @Test func hostileStringsAreBounded() {
        let big = String(repeating: "word \u{1B}[31m", count: 60_000)
        let lines = [
            itemLine(["type": "AgentMessage", "id": String(repeating: "i", count: 10_000), "content": [["text": big]]]),
            itemLine(["type": "UserMessage", "id": "u", "content": [["text": big]]]),
            itemLine(["type": "CommandExecution", "id": "c", "command": ["sh", "-c", big], "aggregated_output": big, "exit_code": 2]),
            itemLine(["type": "McpToolCall", "id": "m", "server": big, "tool": big, "arguments": ["a": big], "result": ["Err": big]]),
            itemLine(["type": "WebSearch", "id": "w", "query": big, "results": [["title": big, "url": big]]]),
            itemLine(["type": "FileChange", "id": "f", "changes": [big: ["type": "update", "unified_diff": "+" + big, "move_path": big]]]),
        ]
        let items = parse(lines)
        #expect(items.count == 6)
        items.forEach(assertBounded)
        for item in items {
            let strings = text(item).map { [$0] } ?? call(item).map { [$0.summary, $0.name, $0.detail ?? ""] } ?? []
            #expect(strings.allSatisfy { !$0.unicodeScalars.contains("\u{1B}") })
        }
    }

    @Test func combiningMarkFloodsStayBounded() {
        let flood = "a" + String(repeating: "\u{301}", count: 200_000) + "\nb"
        let items = parse([itemLine(["type": "AgentMessage", "id": "z", "content": [["text": flood]]])])
        #expect(items.count == 1)
        items.forEach(assertBounded)
    }

    @Test func deeplyNestedJSONIsSkipped() {
        let nested = String(repeating: "[", count: 100_000) + String(repeating: "]", count: 100_000)
        let line = Substring(#"{"type":"event_msg","payload":{"type":"item_completed","item":{"type":"McpToolCall","id":"n","arguments":"# + nested + "}}}")
        #expect(parse([line]).isEmpty)
    }

    @Test func manyPathsAreCapped() {
        var changes: [String: Any] = [:]
        for index in 0..<300 { changes["/p/\(index)"] = ["type": "add", "content": "x"] }
        let items = parse([itemLine(["type": "FileChange", "id": "many", "changes": changes])])
        #expect(items.count == CodexFileChangeMapper.maxPaths)
    }

    @Test func timestampsFallBack() {
        let item: [String: Any] = ["type": "AgentMessage", "id": "t", "content": [["text": "hi"]]]
        #expect(parse([itemLine(item, timestamp: "2026-11-28T10:00:07Z")]).first?.at == date(7))
        let long = String(repeating: "9", count: 100)
        let dated = itemLine(item, timestamp: "2026-11-28T10:00:03.000Z")
        let items = parse([dated, itemLine(item, timestamp: long), itemLine(item, timestamp: nil)])
        #expect(items.map(\.at) == [date(3), date(3), date(3)])
        #expect(parse([itemLine(item, timestamp: nil)]).first?.at == Date(timeIntervalSince1970: 0))
    }

    @Test func errorStatusAndRejectedDurations() {
        let items = parse([
            itemLine(["type": "WebSearch", "id": "e", "query": "q", "status": "error"]),
            itemLine(["type": "CommandExecution", "id": "d", "command": ["ls"], "exit_code": 0, "duration": ["secs": -1]]),
            itemLine(["type": "CommandExecution", "id": "s", "command": 5, "exit_code": 0, "duration": ["secs": 3]]),
        ])
        #expect(call(items[0])?.status == .failed)
        #expect(call(items[1])?.durationMs == nil)
        #expect(call(items[2])?.durationMs == 3000)
        #expect(call(items[2])?.summary == "command")
    }
}

@Suite struct CodexHelperTests {
    @Test func clipKeepsWholeScalars() {
        #expect(CodexText.clip("héllo", maxBytes: 2) == "h")
        #expect(CodexText.clip("héllo", maxBytes: 3) == "hé")
        #expect(CodexText.clip("abc", maxBytes: 3) == "abc")
        #expect(CodexText.clip("abc", maxBytes: 0) == "")
    }

    @Test func blockMarksCutInput() {
        #expect(CodexText.block(String(repeating: "\u{7}", count: 100), maxBytes: 10) == "…")
        #expect(CodexText.block(String(repeating: "ab\n", count: 100), maxBytes: 10) == "ab\nab\na…")
        #expect(CodexText.block("   \n\tx", maxBytes: 100) == "\n\tx")
        #expect(CodexText.optionalBlock(" \n ", maxBytes: 10) == nil)
        #expect(CodexText.optionalBlock(nil, maxBytes: 10) == nil)
        #expect(CodexText.line("\n\nsecond\nthird") == "second")
        #expect(CodexText.line("") == "")
    }

    @Test func diffStatsReadHunkHeaders() {
        #expect(CodexDiffStats(diff: "@@ -x +y @@\n--- a\n+++ b\n") == CodexDiffStats(added: 1, removed: 1))
        #expect(CodexDiffStats(diff: "@@ -1,2,3 +1 @@\n-a\n") == CodexDiffStats(removed: 1))
        #expect(CodexDiffStats(diff: "@@ -1,-2 +1 @@\n-a\n") == CodexDiffStats(removed: 1))
        #expect(CodexDiffStats(diff: "@@ -1, +1 @@\n+a\n") == CodexDiffStats(added: 1))
        #expect(CodexDiffStats(diff: "@@ -1 x @@\n+a\n") == CodexDiffStats(added: 1))
        #expect(CodexDiffStats(diff: "@@ junk\n+a\n") == CodexDiffStats(added: 1))
        #expect(CodexDiffStats(diff: "@@x\n+a\n") == CodexDiffStats(added: 1))
        #expect(CodexDiffStats(diff: "@@ -1,2 +1,2 @@\n\n-a\n+b\n") == CodexDiffStats(added: 1, removed: 1))
        #expect(CodexDiffStats(diff: "@@ -1,2 +1,1 @@\n-a\n@@ -9 +9 @@\n-b\n+c\n") == CodexDiffStats(added: 1, removed: 2))
        #expect(CodexDiffStats(diff: "@@ -1,2 +1,2 @@\n-a\n\\ No newline\n+b\n x\n") == CodexDiffStats(added: 1, removed: 1))
        #expect(CodexDiffStats(diff: "") == CodexDiffStats())
    }

    @Test func lineCounts() {
        #expect(CodexFileChangeMapper.lineCount(nil) == 0)
        #expect(CodexFileChangeMapper.lineCount("") == 0)
        #expect(CodexFileChangeMapper.lineCount("a") == 1)
        #expect(CodexFileChangeMapper.lineCount("a\n") == 1)
    }

    @Test func jsonAndTimeHelpers() {
        #expect(CodexJSON.compact(.number(.infinity)) == "")
        #expect(CodexJSON.mcpResult(nil).text == nil)
        #expect(CodexJSON.searchResults(.string("x")) == nil)
        #expect(CodexTime.milliseconds(nil) == nil)
        #expect(CodexTime.milliseconds(.object(["secs": .number(1)])) == 1000)
        #expect(CodexTime.milliseconds(.object(["secs": .number(.nan)])) == nil)
        #expect(CodexTime.elapsed(from: nil, to: 1) == nil)
        #expect(CodexTime.elapsed(from: 1, to: nil) == nil)
        #expect(CodexTime.elapsed(from: 1, to: 11) == 10)
    }
}
