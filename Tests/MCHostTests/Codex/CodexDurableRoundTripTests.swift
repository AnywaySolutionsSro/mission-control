import Darwin
import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// X5, end to end: a `CodexSession` over a real `BrokerTransport`, a real broker with its
/// socket and journal on a temporary data root (`RoundTrip`), and a `/bin/sh` process that
/// answers as an app-server does. The "app" quits and comes back twice.
@Suite(.timeLimit(.minutes(3)))
struct CodexDurableRoundTripTests {
    private typealias H = CodexHarness
    private typealias R = CodexRestore

    /// An app-server in `/bin/sh`: it answers the handshake, starts a turn for every
    /// `turn/start` and asks to run a command in it (the request has the turn's number), and
    /// ends the turn when that request is answered. Every other request gets an empty result.
    private static var agent: String {
        let thread = H.thread
        let trust = ScriptMatcher.text(H.trustRead([H.cwd: "trusted"]))
        let ask = #"{"id":'$id',"method":"item/commandExecution/requestApproval","params":{"availableDecisions":["accept","decline"],"#
            + #""command":"ls","cwd":"\#(H.cwd)","itemId":"exec-'$id'","kind":"command","threadId":"\#(thread)","turnId":"turn-'$id'"}}"#
        return """
        turn=0
        while IFS= read -r l; do
          id=$(printf '%s' "$l" | sed -n 's/^{"id":\\([0-9]*\\),.*/\\1/p')
          case "$l" in
            *'"result":{"decision"'*)
              printf '%s\\n' '{"method":"serverRequest/resolved","params":{"requestId":'$id',"threadId":"\(thread)"}}'
              printf '%s\\n' '{"method":"turn/completed","params":{"threadId":"\(thread)","turn":{"id":"turn-'$turn'","status":"completed"}}}';;
            *'"method":"initialized"'*) ;;
            *'"method":"initialize"'*) printf '%s\\n' '{"id":'$id',"result":{"userAgent":"octopod/0.172.0"}}';;
            *'"method":"account/read"'*) printf '%s\\n' '{"id":'$id',"result":{"account":{"type":"chatgpt"}}}';;
            *'"method":"config/read"'*) printf '%s\\n' '{"id":'$id',"result":\(trust)}';;
            *'"method":"thread/start"'*)
              printf '%s\\n' '{"id":'$id',"result":{"model":"gpt-6.2-astra","sandbox":{"type":"workspaceWrite"},"thread":{"id":"\(thread)"}}}';;
            *'"method":"turn/start"'*)
              turn=$id
              printf '%s\\n' '{"id":'$id',"result":{"turn":{"id":"turn-'$id'"}}}'
              printf '%s\\n' '{"method":"turn/started","params":{"threadId":"\(thread)","turn":{"id":"turn-'$id'"}}}'
              printf '%s\\n' '\(ask)';;
            *'"method":'*) printf '%s\\n' '{"id":'$id',"result":{}}';;
          esac
        done
        """
    }

    private static func session(_ transport: BrokerTransport) -> (CodexSession, CodexEvents) {
        let session = CodexSession(spec: H.spec(), transport: transport, clock: { Date() }, stopWait: .milliseconds(200), log: { _ in })
        return (session, CodexEvents(session.events))
    }

    private static func isExit(_ event: AgentEvent) -> Bool {
        if case .exited = event { true } else { false }
    }

    private static func ended(_ events: [AgentEvent]) -> [TurnEnd] {
        events.compactMap { if case .turnEnded(let end) = $0 { end } else { nil } }
    }

    @Test func aTurnAndItsOpenRequestSurviveTheAppQuittingTwice() async throws {
        let h = try RoundTrip()
        defer { h.cleanUp() }

        // The app launches the session, sends a message, and quits while the request is open.
        let launched = h.transport(.launch(h.arguments(Self.agent)))
        let (first, shown) = Self.session(launched)
        try await first.start()
        let process = try #require(await launched.identity())
        // The handshake is pinned where the catalog ends: the broker wrote its copy.
        #expect(await codexEventually {
            ((try? FileManager.default.contentsOfDirectory(atPath: h.folder.path)) ?? []).contains { $0.hasPrefix("pinned-") }
        })
        #expect(try await first.send(codexInput("go", id: R.message)) == .startedTurn)
        #expect(await shown.wait { !$0.compactMap(\.codexApproval).isEmpty })
        let request = try #require(shown.approvals.first)
        #expect(!(await first.checkpoint()))
        await first.detach()
        await shown.waitForEnd()
        #expect(!shown.all.contains { Self.isExit($0) || $0 == .approvalCancelled(request.id) })
        #expect(kill(process.pid, 0) == 0 && h.brokers.statuses.isEmpty)

        // The app is back: the same request is shown, and nothing was written to restore it.
        let attached = h.transport(.attach(sessionId: RoundTrip.id))
        let (second, restored) = Self.session(attached)
        try await second.start()
        #expect(await attached.identity() == process)
        #expect(await restored.wait { !$0.compactMap(\.codexApproval).isEmpty })
        #expect(restored.approvals == [request])
        #expect(await second.openRequests == [request.id])
        #expect(restored.all.count { if case .ready = $0 { true } else { false } } == 1)
        let before = try #require(JournalReader.read(directory: h.folder, limits: .init()))
        #expect(before.records.count { $0.direction == .hostToAgent && String(decoding: $0.line, as: UTF8.self).contains("initialize\"") } == 1)
        // The user answers now. The process goes on and ends the turn, which was the user's.
        try await second.answer(request.id, with: .allow(scope: .once, switchMode: nil))
        #expect(await restored.wait { !Self.ended($0).isEmpty })
        #expect(Self.ended(restored.all) == [TurnEnd(outcome: .completed, startedByAgent: false)])
        await #expect(throws: AgentFailure.refused("already answered")) { try await second.answer(request.id, with: .deny(message: nil)) }
        // At rest, and the consumer has everything: the journal is cut.
        #expect(await codexEventually { await second.checkpoint() })
        // The broker has cut it: what is kept is the pinned handshake, and a gap after it.
        #expect(await codexEventually { JournalReader.read(directory: h.folder, limits: .init())?.gaps.isEmpty == false })
        await second.detach()
        await restored.waitForEnd()
        #expect(kill(process.pid, 0) == 0)

        // The app is back again, after the cut: the pinned handshake restores an idle session.
        let again = h.transport(.attach(sessionId: RoundTrip.id))
        let (third, later) = Self.session(again)
        try await third.start()
        #expect(await third.currentTurnId == nil)
        #expect(await third.openRequests.isEmpty)
        #expect(later.all.count { if case .catalog = $0 { true } else { false } } == 1)
        await #expect(throws: AgentFailure.self) { try await third.answer(request.id, with: .deny(message: nil)) }
        // A new turn runs as ever, with a request id no earlier host used.
        #expect(try await third.send(codexInput("more")) == .startedTurn)
        #expect(await later.wait { $0.compactMap(\.codexApproval).last.map { $0.id != request.id } ?? false })
        let next = try #require(later.approvals.last)
        #expect(later.approvals.count == 1)
        try await third.answer(next.id, with: .deny(message: nil))
        #expect(await later.wait { !Self.ended($0).isEmpty })

        // "End session": the process is stopped, and `exited` is the last event.
        let exit = await third.stop()
        #expect(exit.reason == .requested)
        await later.waitForEnd()
        #expect(later.all.last == .exited(exit))
        #expect(await codexEventually { h.brokers.statuses == [BrokerStatus.ok] })
        #expect(await codexEventually { kill(process.pid, 0) != 0 })
    }
}
