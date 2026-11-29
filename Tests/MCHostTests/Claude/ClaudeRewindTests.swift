import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// C4: files are rewound only after a preview the session still stands behind.
@Suite(.timeLimit(.minutes(1)))
struct ClaudeRewindTests {
    private typealias H = SessionHarness
    private typealias C = CommandHarness
    private let message = SessionHarness.first.uuidString.lowercased()
    private let preview = #"{"canRewind":true,"filesChanged":["a.txt"]}"#
    private let refusal = AgentFailure.refused("preview first")

    private func rewind(_ session: ClaudeSession, dryRun: Bool) async throws -> CommandOutput {
        try await session.perform(.rewindFiles(itemId: message, dryRun: dryRun))
    }

    @Test func rewindPreviewsBeforeItRewinds() async throws {
        let (session, transport) = H.make("claude/rewind")
        try await session.start()
        // Nothing was previewed: nothing is rewound, and nothing is asked.
        await #expect(throws: AgentFailure.refused("preview first")) { _ = try await session.perform(.rewindFiles(itemId: message, dryRun: false)) }
        #expect(transport.written.count == 1)
        #expect(try await session.perform(.rewindFiles(itemId: message, dryRun: true)) == .rewindPreview(files: ["a.txt"], added: 0, removed: 3))
        #expect(C.request(transport.written.last) == ["subtype": "rewind_files", "user_message_id": .string(message), "dry_run": true])
        #expect(try await session.perform(.rewindFiles(itemId: message.uppercased(), dryRun: false)) == .done)
        #expect(C.request(transport.written.last)?["dry_run"] == false)
        // One preview allows one rewind.
        await #expect(throws: AgentFailure.refused("preview first")) { _ = try await session.perform(.rewindFiles(itemId: message, dryRun: false)) }
        #expect(transport.written.count == 3)
        #expect(transport.unmetExpectations.isEmpty)
    }

    @Test func aPreviewAllowsOnlyItsOwnMessage() async throws {
        let other = H.second.uuidString.lowercased()
        let (session, transport) = try await C.answering("rewind_files", with: preview)
        _ = try await session.perform(.rewindFiles(itemId: message, dryRun: true))
        await #expect(throws: AgentFailure.refused("preview first")) { _ = try await session.perform(.rewindFiles(itemId: other, dryRun: false)) }
        for id in ["u1", "", "../../x", "-rf", message + "0", "not-a-uuid-not-a-uuid-not-a-uuid-123"] {
            await #expect(throws: AgentFailure.refused("not a message")) { _ = try await session.perform(.rewindFiles(itemId: id, dryRun: true)) }
        }
        #expect(transport.written.count == 2)
    }

    @Test func aRewindTheCliCannotDoIsRefused() async throws {
        let (session, _) = try await C.answering("rewind_files", with: #"{"canRewind":false,"error":"No file checkpoint found"}"#)
        await #expect(throws: AgentFailure.refused("cannot rewind")) { _ = try await rewind(session, dryRun: true) }
        // A preview that failed allows nothing.
        await #expect(throws: refusal) { _ = try await rewind(session, dryRun: false) }
    }

    @Test func aPreviewCountsOnlyWhenItListsTheFiles() async throws {
        for body in [#"{"canRewind":true}"#, #"{"canRewind":true,"filesChanged":"a.txt"}"#, "{}", "null", #"{"canRewind":"yes","filesChanged":[]}"#] {
            let log = SessionLog()
            let (session, _) = try await C.answering("rewind_files", with: body, log: log)
            await #expect(throws: AgentFailure.refused("unreadable answer"), "\(body)") { _ = try await rewind(session, dryRun: true) }
            await #expect(throws: refusal) { _ = try await rewind(session, dryRun: false) }
            _ = await session.stop()
            #expect(log.lines.last?.contains("unreadable-answer=1") == true)
        }
        // A preview that would change no file is a preview.
        let (session, _) = try await C.answering("rewind_files", with: #"{"canRewind":true,"filesChanged":[]}"#)
        #expect(try await rewind(session, dryRun: true) == .rewindPreview(files: [], added: 0, removed: 0))
    }

    @Test func aRewindThatWasSentButNotConfirmedSaysSo() async throws {
        let log = SessionLog()
        let script = H.script([C.expect("rewind_files"), C.answer(preview), C.expect("rewind_files", as: "r2"), C.answer("{}", to: "r2")])
        let (session, _) = H.make(script, log: log)
        try await session.start()
        _ = try await rewind(session, dryRun: true)
        // Not `done`: the answer does not say it happened. Not a failure either: it was sent.
        #expect(try await rewind(session, dryRun: false) == .text("The rewind was sent, but the agent did not confirm it."))
        _ = await session.stop()
        #expect(log.lines.last?.contains("rewind-unconfirmed=1") == true)
        // A plain no is a refusal.
        let refused = H.script([C.expect("rewind_files"), C.answer(preview), C.expect("rewind_files", as: "r2"), C.answer(#"{"canRewind":false}"#, to: "r2")])
        let (other, _) = H.make(refused)
        try await other.start()
        _ = try await rewind(other, dryRun: true)
        await #expect(throws: AgentFailure.refused("cannot rewind")) { _ = try await rewind(other, dryRun: false) }
    }

    // MARK: A preview goes stale

    @Test func aTurnThatBeginsAfterThePreviewVoidsIt() async throws {
        let script = H.script([C.expect("rewind_files"), C.answer(preview), H.expectUser, H.initLine()])
        let (session, transport) = H.make(script)
        try await session.start()
        _ = try await rewind(session, dryRun: true)
        _ = try await session.send(H.input("change a file", id: H.second))
        #expect(await H.events(session, until: H.isTurnStart).last == .turnStarted(id: nil))
        await #expect(throws: refusal) { _ = try await rewind(session, dryRun: false) }
        #expect(transport.written.count == 3)
    }

    @Test func aTurnThatEndsAfterThePreviewVoidsIt() async throws {
        // An agent's own turn (a background task ended): no message of ours, an init and a result.
        let result = H.send(#"{"type":"result","subtype":"success","is_error":false}"#)
        let script = H.script([H.expectUser, H.initLine(), C.expect("rewind_files"), C.answer(preview), H.expectAny, result])
        let (session, transport) = H.make(script)
        try await session.start()
        _ = try await session.send(H.input("work", id: H.second))
        #expect(await H.events(session, until: H.isTurnStart).last == .turnStarted(id: nil))
        // Previewed while the turn runs: shown, and not recorded.
        #expect(try await rewind(session, dryRun: true) == .rewindPreview(files: ["a.txt"], added: 0, removed: 0))
        #expect(await session.previewedRewind == nil)
        await #expect(throws: refusal) { _ = try await rewind(session, dryRun: false) }
        // The turn ends: still nothing to rewind to without a new preview.
        _ = try await session.send(H.input("more", id: UUID()))
        #expect(await H.events(session, until: H.isTurnEnd).last == .turnEnded(TurnEnd(outcome: .completed, startedByAgent: false)))
        await #expect(throws: refusal) { _ = try await rewind(session, dryRun: false) }
        #expect(transport.written.count == 4)
    }

    @Test func aPreviewWhileAMessageWaitsForItsTurnIsNotRecorded() async throws {
        let script = H.script([H.expectUser, C.expect("rewind_files"), C.answer(preview)])
        let (session, _) = H.make(script)
        try await session.start()
        _ = try await session.send(H.input("work", id: H.second))
        #expect(try await rewind(session, dryRun: true) == .rewindPreview(files: ["a.txt"], added: 0, removed: 0))
        #expect(await session.previewedRewind == nil)
        await #expect(throws: refusal) { _ = try await rewind(session, dryRun: false) }
    }

    @Test func aTurnWhileTheDryRunIsInFlightVoidsIt() async throws {
        // A whole turn, begun and ended, between the request and its answer: none runs when
        // the answer comes, and the preview is void all the same.
        for between in [[H.initLine(), H.send(#"{"type":"result","subtype":"success","is_error":false}"#)], [H.initLine()],
                        [H.send(#"{"type":"result","subtype":"success","is_error":false}"#)]] {
            let script = H.script([C.expect("rewind_files")] + between + [C.answer(preview)])
            let (session, transport) = H.make(script)
            try await session.start()
            #expect(try await rewind(session, dryRun: true) == .rewindPreview(files: ["a.txt"], added: 0, removed: 0))
            #expect(await session.previewedRewind == nil)
            await #expect(throws: refusal) { _ = try await rewind(session, dryRun: false) }
            #expect(transport.written.count == 2)
        }
    }

    @Test func aRewindWaitsForTheTurnToEnd() async throws {
        let script = H.script([C.expect("rewind_files"), C.answer(preview), H.expectUser])
        let (session, transport) = H.make(script)
        try await session.start()
        _ = try await rewind(session, dryRun: true)
        // A message was sent and its turn has not begun: the preview still stands, the rewind waits.
        _ = try await session.send(H.input("work", id: H.second))
        await #expect(throws: AgentFailure.refused("turn running")) { _ = try await rewind(session, dryRun: false) }
        #expect(transport.written.count == 3)
    }
}
