import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// X4: a thread's history through `thread/turns/list`.
@Suite(.timeLimit(.minutes(2))) struct CodexHistoryTests {
    typealias H = CodexHarness
    typealias S = CodexStep

    static func message(_ id: String, _ text: String) -> JSONValue {
        ["type": "agentMessage", "id": .string(id), "text": .string(text), "phase": "final_answer"]
    }

    static func turn(_ id: JSONValue, _ items: [JSONValue]) -> JSONValue {
        ["id": id, "status": "completed", "items": .array(items), "startedAt": 1_800_000_000]
    }

    static func page(_ turns: [JSONValue], next: JSONValue = .null) -> AgentScript.Step {
        S.reply(["data": .array(turns), "nextCursor": next])
    }

    private func lists(_ harness: H) -> [JSONValue] {
        harness.written.filter { $0["method"] == "thread/turns/list" }
    }

    @Test func historyPagesUntilTheCursorEnds() async throws {
        let harness = try await H.started(["codex/history"])
        let rows = try await harness.session.history()
        #expect(rows.count == 7)
        #expect(rows.map(\.id) == ["item-1", "exec-1", "msg-1", "item-2", "msg-2", "item-3", "msg-3"])
        #expect(rows.first?.kind == .userMessage(text: "list the files"))
        #expect(rows[1].toolCall?.status == .succeeded)
        #expect(lists(harness).count == 2)
        #expect(lists(harness).first?["params"] == ["threadId": .string(H.thread), "sortDirection": "asc", "itemsView": "full"])
        #expect(harness.written.last?["params"]?["cursor"] == "page-2")
        #expect(harness.transport.inner.unmetExpectations.isEmpty)
    }

    /// A row read from history names its turn, so a fork or a rewind "at this row" works
    /// on a conversation the host did not drive.
    @Test func aRowOfTheHistoryNamesItsTurn() async throws {
        let harness = try await H.started(["codex/history"], then: [S.expect("thread/revert"), S.reply([:])])
        _ = try await harness.session.history()
        _ = try await harness.session.perform(.rewindConversation(itemId: "msg-2"))
        #expect(harness.written.last?["params"]?["beforeTurnId"] == "turn-2")
    }

    /// The running turn's rows are streamed. Read as history they would be closed, and what
    /// the turn says next would be lost.
    @Test func theTurnThatRunsIsNotReadAsHistory() async throws {
        let live = S.note("item/completed", ["item": Self.message("msg-live", "done"), "threadId": .string(H.thread), "turnId": "turn-1"])
        let harness = try await H.started([], then: S.turnStarts() + [
            S.expect("thread/turns/list"),
            Self.page([Self.turn("turn-0", [Self.message("msg-old", "earlier")]), Self.turn("turn-1", [Self.message("msg-live", "do")])]),
            live,
        ])
        _ = try await harness.session.send(codexInput("go"))
        #expect(try await harness.session.history().map(\.id) == ["msg-old"])
        #expect(await harness.events.wait { $0.contains { $0.codexItem?.kind == .assistantText(text: "done") } })
    }

    @Test func aCursorThatRepeatsOrIsNotACursorEndsTheReading() async throws {
        let one = [Self.turn("turn-1", [Self.message("msg-1", "a")])]
        let two = [Self.turn("turn-2", [Self.message("msg-2", "b")])]
        let looping = try await H.started([], then: [
            S.expect("thread/turns/list"), Self.page(one, next: "again"), S.expect("thread/turns/list"), Self.page(two, next: "again"),
        ])
        #expect(try await looping.session.history().map(\.id) == ["msg-1", "msg-2"])
        #expect(lists(looping).count == 2)
        for cursor: JSONValue in ["", 7, ["a": 1], .string(String(repeating: "c", count: CodexHistory.maxCursorBytes + 1))] {
            let harness = try await H.started([], then: [S.expect("thread/turns/list"), Self.page(one, next: cursor)])
            #expect(try await harness.session.history().map(\.id) == ["msg-1"])
            #expect(lists(harness).count == 1)
        }
    }

    @Test func theReadingStopsAfterItsLastPage() async throws {
        let pages = (0..<CodexHistory.maxPages + 3).flatMap { index in
            [S.expect("thread/turns/list"), Self.page([Self.turn(.string("turn-\(index)"), [Self.message("msg-\(index)", "x")])], next: .string("c\(index)"))]
        }
        let harness = try await H.started([], then: pages)
        #expect(try await harness.session.history().count == CodexHistory.maxPages)
        #expect(lists(harness).count == CodexHistory.maxPages)
        #expect(harness.log.lines.contains("codex session s1: history cut at 64 pages"))
    }

    @Test func onlyTheNewestRowsAreKept() {
        let rows = (0..<CodexHistory.maxRows + 10).map { TimelineItem(id: "r\($0)", at: CodexMapping.t0, kind: .assistantText(text: "x")) }
        #expect(CodexHistory.newest(rows).count == CodexHistory.maxRows)
        #expect(CodexHistory.newest(rows).first?.id == "r10")
        #expect(CodexHistory.newest(Array(rows.prefix(3))).map(\.id) == ["r0", "r1", "r2"])
    }

    @Test func hostileHistoryIsReadAsFarAsItCanBe() async throws {
        let turns: [JSONValue] = [
            Self.turn("../turn", [Self.message("msg-1", "kept \u{1B}[31mclean\u{202E}")]), Self.turn(7, [Self.message("msg-2", "also kept")]),
            Self.turn("turn-3", [Self.message("octopod-notice-1", "not a row"), ["type": "madeUp", "id": "x"], "text"]), "text", .null,
            ["id": "turn-4"],
        ]
        let harness = try await H.started([], then: [
            S.expect("thread/turns/list"), Self.page(turns), S.expect("thread/revert"), S.reply([:]),
            S.expect("thread/turns/list"), S.reply(["data": "text"]), S.expect("thread/turns/list"), S.error(-32_603, "secret"),
        ])
        let rows = try await harness.session.history()
        #expect(rows.map(\.id) == ["msg-1", "msg-2"])
        #expect(rows.first?.kind == .assistantText(text: "kept clean"))
        // A turn whose id is not an id is not learned: the row's own id is all Codex is told.
        _ = try await harness.session.perform(.rewindConversation(itemId: "msg-1"))
        #expect(harness.written.last?["params"]?["beforeTurnId"] == "msg-1")
        #expect(try await harness.session.history().isEmpty)
        await #expect(throws: AgentFailure.refused("rpc error -32603")) { _ = try await harness.session.history() }
    }
}
