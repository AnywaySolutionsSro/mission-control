import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// U12: Codex's collab calls. Only `spawnAgent` starts a subagent (`Agent`); `wait` and the
/// others are `Agents` calls. A spawned subagent's thread reports its tokens
/// (`thread/tokenUsage/updated` naming that thread), shown on its spawn call. The fixture
/// `codex/lines-subagents.jsonl` is constructed, not recorded.
struct CodexSubagentTests {
    typealias M = CodexMapping
    let t0 = M.t0
    static let subagent = "01a223fb-0000-7000-8000-000000000002"

    private func openedMapper() -> CodexEventMapper {
        var mapper = CodexEventMapper(sessionId: "s1")
        _ = mapper.threadOpened(["thread": ["id": .string(M.thread)], "model": "gpt-6.2-astra"], mode: .rules, subscription: nil)
        return mapper
    }

    /// Each fixture message mapped one second after the one before.
    private func mapFixture() throws -> [[AgentEvent]] {
        var mapper = openedMapper()
        return try CodexFixture.messages("lines-subagents").enumerated().map { index, message in
            mapper.map(message, at: t0 + TimeInterval(index))
        }
    }

    @Test func aSpawnIsAnAgentAndAWaitIsNot() throws {
        let events = try mapFixture()
        let spawn = events[1].compactMap(\.codexToolCall)
        #expect(spawn.map(\.name) == [CodexEventMapper.agentTool])
        let wait = events[4].compactMap(\.codexToolCall)
        #expect(wait.map(\.name) == [CodexEventMapper.collabTool])
        #expect(wait.first?.summary == "wait")
        #expect(events[6].compactMap(\.codexToolCall).map(\.status) == [.succeeded])
    }

    @Test func theSubagentsThreadReportsItsTokensOnItsSpawn() throws {
        let events = try mapFixture()
        let updates = [events[3], events[5]].map { $0.compactMap(\.codexItem) }
        #expect(updates.map { $0.map(\.id) } == [["call-spawn-1"], ["call-spawn-1"]])
        #expect(updates.map { $0.compactMap { item -> Int? in
            if case .toolCall(let call) = item.kind { call.tokens } else { nil }
        } } == [[4_100], [9_800]])
        // The row keeps the time its call started at, and its end.
        #expect(updates.flatMap { $0 }.allSatisfy { $0.at == t0 + 1 })
        #expect(updates.flatMap { $0 }.compactMap { item -> ToolCall.Status? in
            if case .toolCall(let call) = item.kind { call.status } else { nil }
        } == [.succeeded, .succeeded])
        // The session's own thread is the session's usage, never a subagent's.
        guard case .metrics? = events[7].first else { Issue.record("no metrics"); return }
        #expect(events[7].compactMap(\.codexItem).isEmpty)
    }

    @Test func anotherThreadsUsageWithoutASpawnSaysNothing() {
        var mapper = openedMapper()
        let usage = M.notification("thread/tokenUsage/updated", [
            "threadId": .string(Self.subagent), "tokenUsage": ["total": ["totalTokens": 50], "last": ["totalTokens": 50], "modelContextWindow": 100],
        ])
        #expect(mapper.map(usage, at: t0).isEmpty)
    }

    @Test func aHostileOrRepeatedCountChangesNothing() {
        var mapper = openedMapper()
        _ = mapper.map(M.notification("turn/started", ["threadId": .string(M.thread), "turn": ["id": "turn-1"]]), at: t0)
        let spawn: JSONValue = [
            "type": "collabAgentToolCall", "id": "s1", "tool": "spawnAgent", "status": "completed", "senderThreadId": .string(M.thread),
            "receiverThreadIds": [.string(Self.subagent)],
        ]
        _ = mapper.map(M.notification("item/completed", ["item": spawn, "threadId": .string(M.thread)]), at: t0)
        func usage(_ total: JSONValue) -> JSONRPCMessage {
            M.notification("thread/tokenUsage/updated", ["threadId": .string(Self.subagent), "tokenUsage": ["total": ["totalTokens": total]]])
        }
        for hostile: JSONValue in [-1, 2.5, 1e300, "many", .null] {
            #expect(mapper.map(usage(hostile), at: t0).isEmpty)
        }
        #expect(mapper.map(usage(7), at: t0).compactMap(\.codexToolCall).map(\.tokens) == [7])
        #expect(mapper.map(usage(7), at: t0).isEmpty)
        // The spawn reported again keeps the count it had.
        #expect(mapper.map(M.notification("item/completed", ["item": spawn, "threadId": .string(M.thread)]), at: t0).isEmpty)
    }

    @Test func aRunningSpawnKeepsItsCountWhenItCompletes() {
        var mapper = openedMapper()
        _ = mapper.map(M.notification("turn/started", ["threadId": .string(M.thread), "turn": ["id": "turn-1"]]), at: t0)
        let running: JSONValue = [
            "type": "collabAgentToolCall", "id": "s1", "tool": "spawnAgent", "status": "inProgress", "senderThreadId": .string(M.thread),
            "receiverThreadIds": [.string(Self.subagent)],
        ]
        _ = mapper.map(M.notification("item/started", ["item": running, "threadId": .string(M.thread)]), at: t0)
        let usage = M.notification("thread/tokenUsage/updated", ["threadId": .string(Self.subagent), "tokenUsage": ["total": ["totalTokens": 30]]])
        let counted = mapper.map(usage, at: t0 + 1).compactMap(\.codexToolCall)
        #expect(counted.map(\.tokens) == [30] && counted.map(\.status) == [.running])
        var done = running
        if case .object(var members) = running {
            members["status"] = "completed"
            done = .object(members)
        }
        let finished = mapper.map(M.notification("item/completed", ["item": done, "threadId": .string(M.thread)]), at: t0 + 2)
        #expect(finished.compactMap(\.codexToolCall).map(\.tokens) == [30])
        #expect(finished.compactMap(\.codexItem).map(\.at) == [t0])
    }

    /// Review: a spawn closed with its turn stays closed when its subagent reports later.
    @Test func aLateReportNeverRevivesAClosedSpawn() {
        var mapper = openedMapper()
        _ = mapper.map(M.notification("turn/started", ["threadId": .string(M.thread), "turn": ["id": "turn-1"]]), at: t0)
        let running: JSONValue = [
            "type": "collabAgentToolCall", "id": "s1", "tool": "spawnAgent", "status": "inProgress", "senderThreadId": .string(M.thread),
            "receiverThreadIds": [.string(Self.subagent)],
        ]
        _ = mapper.map(M.notification("item/started", ["item": running, "threadId": .string(M.thread)]), at: t0)
        let ended = mapper.map(M.notification("turn/completed", [
            "threadId": .string(M.thread), "turn": ["id": "turn-1", "status": "completed"],
        ]), at: t0 + 1)
        #expect(ended.compactMap(\.codexToolCall).map(\.status) == [.failed])
        let usage = M.notification("thread/tokenUsage/updated", ["threadId": .string(Self.subagent), "tokenUsage": ["total": ["totalTokens": 40]]])
        let late = mapper.map(usage, at: t0 + 2).compactMap(\.codexToolCall)
        #expect(late.map(\.status) == [.failed] && late.map(\.tokens) == [40])
        #expect(!late.contains { $0.status == .running })
    }

    @Test func theSpawnsRememberedAreBounded() {
        var mapper = openedMapper()
        for index in 0..<(CodexEventMapper.maxSpawnedAgents + 3) {
            let item: JSONValue = [
                "type": "collabAgentToolCall", "id": .string("s\(index)"), "tool": "spawnAgent", "status": "completed",
                "senderThreadId": .string(M.thread), "receiverThreadIds": [.string("sub-\(index)")],
            ]
            _ = mapper.map(M.notification("item/completed", ["item": item, "threadId": .string(M.thread)]), at: t0)
        }
        #expect(mapper.spawned.count == CodexEventMapper.maxSpawnedAgents)
        let usage = M.notification("thread/tokenUsage/updated", ["threadId": "sub-0", "tokenUsage": ["total": ["totalTokens": 1]]])
        #expect(mapper.map(usage, at: t0).isEmpty)
    }

    @Test func aThreadNamedAgainByAnotherSpawnStartsThatSpawnsCountAfresh() {
        var mapper = openedMapper()
        _ = mapper.map(M.notification("turn/started", ["threadId": .string(M.thread), "turn": ["id": "turn-1"]]), at: t0)
        func spawn(_ id: String) -> JSONRPCMessage {
            let item: JSONValue = [
                "type": "collabAgentToolCall", "id": .string(id), "tool": "spawnAgent", "status": "completed",
                "senderThreadId": .string(M.thread), "receiverThreadIds": [.string(Self.subagent)],
            ]
            return M.notification("item/completed", ["item": item, "threadId": .string(M.thread)])
        }
        let usage = M.notification("thread/tokenUsage/updated", ["threadId": .string(Self.subagent), "tokenUsage": ["total": ["totalTokens": 70]]])
        _ = mapper.map(spawn("s1"), at: t0)
        #expect(mapper.map(usage, at: t0 + 1).compactMap(\.codexToolCall).map(\.tokens) == [70])
        // The second call does not take the first one's count, nor its start.
        let second = mapper.map(spawn("s2"), at: t0 + 2)
        #expect(second.compactMap(\.codexToolCall).map(\.tokens) == [nil])
        #expect(second.compactMap(\.codexItem).map(\.id) == ["s2"])
        #expect(second.compactMap(\.codexItem).map(\.at) == [t0 + 2])
        // The thread's reports go to the newer call now.
        #expect(mapper.map(usage, at: t0 + 3).compactMap(\.codexItem).map(\.id) == ["s2"])
    }
}
