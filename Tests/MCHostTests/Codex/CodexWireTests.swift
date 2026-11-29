import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// X1: the hand-written subset of the app-server schema (codex-cli 0.172). Decoding is
/// tolerant: an unknown item type survives as `unknown`, an unknown server request is
/// `unsupported`, and nothing malformed becomes an approval.
struct CodexWireTests {
    @Test func itemsDecodeAndUnknownOnesSurvive() {
        #expect(CodexThreadItem.decode(["type": "commandExecution", "id": "e1", "command": "echo hi", "status": "inProgress", "cwd": "/ws"]) != nil)
        #expect(CodexThreadItem.decode(["type": "hologram", "id": "h1"]) == .unknown(type: "hologram", id: "h1"))
        #expect(CodexThreadItem.decode(["id": "x"]) == nil)
    }

    @Test func anUnknownItemNeedNotHaveAnId() {
        #expect(CodexThreadItem.decode(["type": "reasoning"]) == .unknown(type: "reasoning", id: nil))
        #expect(CodexThreadItem.decode(["type": "sleep", "id": 3]) == .unknown(type: "sleep", id: nil))
        #expect(CodexThreadItem.decode("not an object") == nil)
        #expect(CodexThreadItem.decode(["type": 3, "id": "x"]) == nil)
    }

    @Test func idsAndListsAreBounded() {
        let longId = String(repeating: "i", count: WireField.maxIdBytes + 1)
        #expect(CodexThreadItem.decode(["type": "plan", "id": .string(longId), "text": "x"]) == nil)
        let maxId = String(repeating: "i", count: WireField.maxIdBytes)
        #expect(CodexThreadItem.decode(["type": "plan", "id": .string(maxId), "text": "x"]) == .plan(id: maxId, text: "x"))
        let many = JSONValue.array(Array(repeating: ["type": "text", "text": "a"], count: 600))
        guard case .userMessage(let message)? = CodexThreadItem.decode(["type": "userMessage", "id": "u", "content": many]) else {
            Issue.record("a user message expected"); return
        }
        #expect(message.content.count == WireField.maxListCount)
        let changes = JSONValue.array(Array(repeating: ["path": "/a", "kind": ["type": "add"], "diff": ""], count: 600))
        guard case .fileChange(let change)? = CodexThreadItem.decode(["type": "fileChange", "id": "f", "status": "completed", "changes": changes])
        else { Issue.record("a file change expected"); return }
        #expect(change.changes.count == 512)
        let receivers = JSONValue.array([.string(longId), "t1"] + Array(repeating: "t", count: 600))
        guard case .collabAgentToolCall(let call)? = CodexThreadItem.decode([
            "type": "collabAgentToolCall", "id": "a", "tool": "wait", "status": "completed", "senderThreadId": "t0",
            "receiverThreadIds": receivers,
        ]) else { Issue.record("a subagent call expected"); return }
        #expect(call.receiverThreadIds.count == 511); #expect(call.receiverThreadIds.first == "t1")
    }

    /// N1: ids inside items are bounded too.
    @Test func everyItemIdIsBounded() {
        let long = JSONValue.string(String(repeating: "x", count: WireField.maxIdBytes + 1))
        #expect(CodexThreadItem.decode(["type": "hologram", "id": long]) == .unknown(type: "hologram", id: nil))
        #expect(CodexThreadItem.decode(["type": "hologram", "id": ""]) == .unknown(type: "hologram", id: nil))
        #expect(CodexThreadItem.decode(["type": "userMessage", "id": "u", "content": [], "clientId": long])
            == .userMessage(CodexUserMessage(id: "u", content: [], clientId: nil)))
        #expect(CodexThreadItem.decode(["type": "commandExecution", "id": "e", "command": "c", "status": "completed", "processId": long])
            == .commandExecution(CodexCommandExecution(id: "e", command: "c", cwd: nil, status: .completed, aggregatedOutput: nil,
                                                       exitCode: nil, durationMs: nil, processId: nil)))
        #expect(CodexThreadItem.decode(["type": "collabAgentToolCall", "id": "a", "tool": "wait", "status": "completed",
                                        "senderThreadId": long]) == nil)
        #expect(CodexThreadItem.decode(["type": "subAgentActivity", "id": "s", "agentPath": "/a", "agentThreadId": long,
                                        "kind": "started"]) == nil)
    }

    @Test func aKnownItemWithoutItsFieldsIsDropped() {
        let broken: [JSONValue] = [
            ["type": "commandExecution", "id": "e1", "status": "inProgress"],
            ["type": "commandExecution", "command": "ls", "status": "inProgress"],
            ["type": "commandExecution", "id": "", "command": "ls", "status": "inProgress"],
            ["type": "commandExecution", "id": "e1", "command": "ls"],
            ["type": "agentMessage", "id": "m"], ["type": "plan", "id": "p"], ["type": "userMessage", "id": "u"],
            ["type": "fileChange", "id": "f", "status": "completed"], ["type": "mcpToolCall", "id": "m", "status": "completed"],
            ["type": "webSearch", "id": "w"], ["type": "imageView", "id": "i"], ["type": "enteredReviewMode", "id": "r"],
            ["type": "collabAgentToolCall", "id": "c"], ["type": "subAgentActivity", "id": "s"],
        ]
        for item in broken { #expect(CodexThreadItem.decode(item) == nil, "\(item)") }
    }

    @Test func everyItemTypeKeepsWhatTheMapperNeeds() throws {
        let items = try CodexFixture.messages("lines-turn").compactMap { message -> CodexThreadItem? in
            guard case .notification("item/completed", let params) = message else { return nil }
            return params["item"].flatMap(CodexThreadItem.decode)
        }
        #expect(items == [CodexThreadItem](arrayLiteral:
            .userMessage(CodexUserMessage(id: "u1", content: [.text("Run echo hi")], clientId: "C1")),
            .commandExecution(CodexCommandExecution(
                id: "exec-1", command: "/bin/zsh -lc 'echo hi'", cwd: "/ws", status: .completed,
                aggregatedOutput: "hi\n", exitCode: 0, durationMs: 42, processId: nil)),
            .agentMessage(CodexAgentMessage(id: "msg-1", text: "done", phase: "final_answer")),
        ))
    }

    @Test func theRestOfTheItemsDecode() {
        let cases: [(JSONValue, CodexThreadItem)] = [
            (["type": "plan", "id": "p1", "text": "1. read"], .plan(id: "p1", text: "1. read")),
            (["type": "contextCompaction", "id": "c1"], .contextCompaction(id: "c1")),
            (["type": "enteredReviewMode", "id": "r1", "review": "main"], .reviewMode(id: "r1", entered: true, text: "main")),
            (["type": "exitedReviewMode", "id": "r2", "review": "ok"], .reviewMode(id: "r2", entered: false, text: "ok")),
            (["type": "imageView", "id": "i1", "path": "/a.png"], .imageView(id: "i1", path: "/a.png")),
            (["type": "webSearch", "id": "w1", "query": "swift", "action": ["type": "search"]],
             .webSearch(CodexWebSearch(id: "w1", query: "swift", action: "search"))),
            (["type": "webSearch", "id": "w2", "query": "x", "action": .null], .webSearch(CodexWebSearch(id: "w2", query: "x", action: nil))),
            (["type": "fileChange", "id": "f1", "status": "declined", "changes": [
                ["path": "/a", "kind": ["type": "add"], "diff": "+a"],
                ["path": "/b", "kind": ["type": "update", "move_path": "/c"], "diff": "-b"],
                ["path": "/d", "kind": ["type": "delete"], "diff": ""],
                ["path": "/e", "kind": ["type": "teleport"], "diff": ""],
                ["path": "/f"],
                ["kind": ["type": "add"], "diff": ""],
            ]], .fileChange(CodexFileChangeItem(id: "f1", changes: [
                CodexFileUpdate(path: "/a", kind: .add, diff: "+a"), CodexFileUpdate(path: "/b", kind: .update(movePath: "/c"), diff: "-b"),
                CodexFileUpdate(path: "/d", kind: .delete, diff: ""), CodexFileUpdate(path: "/e", kind: .unknown, diff: ""),
                CodexFileUpdate(path: "/f", kind: .unknown, diff: ""),
            ], status: .declined))),
            (["type": "mcpToolCall", "id": "m1", "server": "node_repl", "tool": "js", "status": "failed",
              "arguments": ["code": "1"], "error": ["message": "boom"], "durationMs": 5],
             .mcpToolCall(CodexMcpToolCall(id: "m1", server: "node_repl", tool: "js", status: .failed,
                                           arguments: ["code": "1"], result: nil, error: "boom", durationMs: 5))),
            (["type": "mcpToolCall", "id": "m2", "server": "s", "tool": "t", "status": "completed", "result": ["content": []]],
             .mcpToolCall(CodexMcpToolCall(id: "m2", server: "s", tool: "t", status: .completed,
                                           arguments: .null, result: ["content": []], error: nil, durationMs: nil))),
            (["type": "collabAgentToolCall", "id": "a1", "tool": "spawnAgent", "status": "interrupted", "senderThreadId": "t0",
              "receiverThreadIds": ["t1", 2], "prompt": "go", "model": "m", "agentsStates": [:]],
             .collabAgentToolCall(CodexCollabAgentCall(id: "a1", tool: "spawnAgent", status: .interrupted, senderThreadId: "t0",
                                                       receiverThreadIds: ["t1"], prompt: "go", model: "m"))),
            (["type": "subAgentActivity", "id": "s1", "agentPath": "/root/a", "agentThreadId": "t1", "kind": "started"],
             .subAgentActivity(CodexSubAgentActivity(id: "s1", agentPath: "/root/a", agentThreadId: "t1", kind: "started", model: nil))),
            (["type": "commandExecution", "id": "e", "command": "c", "status": "sleeping", "exitCode": 1.5],
             .commandExecution(CodexCommandExecution(id: "e", command: "c", cwd: nil, status: .unknown, aggregatedOutput: nil,
                                                     exitCode: nil, durationMs: nil, processId: nil))),
        ]
        for (wire, item) in cases { #expect(CodexThreadItem.decode(wire) == item, "\(wire)") }
    }

    @Test func userInputsOfUnknownKindsAreLeftOut() {
        let wire: JSONValue = ["type": "userMessage", "id": "u", "content": [
            ["type": "text", "text": "a"], ["type": "audio"], ["type": "localImage", "path": "/i"],
            ["type": "skill", "name": "s", "path": "/s"], ["type": "mention", "name": "m", "path": "/m"],
            ["type": "text"], ["type": "skill", "name": "s"], "loose",
        ]]
        #expect(CodexThreadItem.decode(wire) == .userMessage(CodexUserMessage(
            id: "u", content: [.text("a"), .localImage(path: "/i"), .skill(name: "s", path: "/s"), .mention(name: "m", path: "/m")],
            clientId: nil)))
    }

    @Test func aSubagentCallWithoutReceiversHasNone() {
        let wire: JSONValue = ["type": "collabAgentToolCall", "id": "a", "tool": "wait", "status": "completed", "senderThreadId": "t0"]
        #expect(CodexThreadItem.decode(wire) == .collabAgentToolCall(CodexCollabAgentCall(
            id: "a", tool: "wait", status: .completed, senderThreadId: "t0", receiverThreadIds: [], prompt: nil, model: nil)))
    }

    @Test func theItemIdIsReadForEveryCase() {
        let items: [CodexThreadItem] = [
            .userMessage(CodexUserMessage(id: "u", content: [], clientId: nil)),
            .agentMessage(CodexAgentMessage(id: "a", text: "", phase: nil)),
            .commandExecution(CodexCommandExecution(id: "c", command: "", cwd: nil, status: .unknown, aggregatedOutput: nil,
                                                    exitCode: nil, durationMs: nil, processId: nil)),
            .fileChange(CodexFileChangeItem(id: "f", changes: [], status: .completed)),
            .mcpToolCall(CodexMcpToolCall(id: "m", server: "", tool: "", status: .completed, arguments: .null, result: nil,
                                          error: nil, durationMs: nil)),
            .webSearch(CodexWebSearch(id: "w", query: "", action: nil)),
            .collabAgentToolCall(CodexCollabAgentCall(id: "k", tool: "", status: .completed, senderThreadId: "", receiverThreadIds: [],
                                                      prompt: nil, model: nil)),
            .subAgentActivity(CodexSubAgentActivity(id: "s", agentPath: "", agentThreadId: "", kind: "", model: nil)),
        ]
        #expect(items.map(\.id) == ["u", "a", "c", "f", "m", "w", "k", "s"])
        let simple: [CodexThreadItem] = [
            .plan(id: "1", text: ""), .contextCompaction(id: "2"), .reviewMode(id: "3", entered: true, text: ""),
            .imageView(id: "4", path: ""), .unknown(type: "x", id: "5"), .unknown(type: "x", id: nil),
        ]
        #expect(simple.map(\.id) == ["1", "2", "3", "4", "5", nil])
    }
}
