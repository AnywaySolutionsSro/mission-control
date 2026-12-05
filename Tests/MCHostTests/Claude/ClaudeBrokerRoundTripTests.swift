import Darwin
import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// C5: `ClaudeSession` over the real `BrokerTransport`, the real broker (B2's `BrokerMain`,
/// in this process), its socket and its journal, on a temporary data root. The agent is a
/// `/bin/sh` script that speaks just enough of the protocol; it never is a real `claude`.
@Suite(.realProcesses, .timeLimit(.minutes(2)))
struct ClaudeBrokerRoundTripTests {
    private typealias H = SessionHarness
    private typealias R = RestoreHarness
    private let f1 = AgentRequestID(raw: "f1")

    /// The lines the scripted agent writes.
    private static let asked = R.request("f1")
    private static let script = #"""
        while IFS= read -r l; do
          case "$l" in
            *'"subtype":"initialize"'*)
              id=${l#*'"request_id":"'}; id=${id%%'"'*}
              printf '%s\n' '{"type":"control_response","response":{"subtype":"success","request_id":"'"$id"'","response":REPLY}}' ;;
            *'"type":"user"'*)
              printf '%s\n' 'NAMED'
              printf '%s\n' 'INIT'
              printf '%s\n' 'ASKED' ;;
            *'"type":"control_response"'*)
              printf '%s\n' "$l" >> 'ANSWERS'
              printf '%s\n' 'RESULT' ;;
            *'"type":"control_request"'*)
              id=${l#*'"request_id":"'}; id=${id%%'"'*}
              printf '%s\n' '{"type":"control_response","response":{"subtype":"success","request_id":"'"$id"'","response":{}}}' ;;
          esac
        done
        """#

    /// A host on a temporary data root, the scripted agent, and the file in which the agent
    /// notes every answer it was given.
    private struct Host {
        let trip: RoundTrip
        let answers: URL

        init() throws {
            trip = try RoundTrip()
            answers = trip.root.url.appendingPathComponent("answers.txt", isDirectory: false)
        }

        var arguments: BrokerArguments {
            trip.arguments(
                ClaudeBrokerRoundTripTests.script.replacingOccurrences(of: "REPLY", with: SessionHarness.reply)
                    .replacingOccurrences(of: "NAMED", with: RestoreHarness.lifecycle("started"))
                    .replacingOccurrences(of: "INIT", with: RestoreHarness.initLine())
                    .replacingOccurrences(of: "ASKED", with: ClaudeBrokerRoundTripTests.asked)
                    .replacingOccurrences(of: "RESULT", with: RestoreHarness.result)
                    .replacingOccurrences(of: "ANSWERS", with: answers.path))
        }

        func session(_ mode: BrokerTransport.Mode) -> (ClaudeSession, BrokerTransport) {
            let transport = trip.transport(mode)
            let session = ClaudeSession(spec: SessionHarness.spec(), transport: transport, clock: { Date() }, log: { _ in })
            return (session, transport)
        }

        /// What the agent was answered, one line each.
        var answered: [String] {
            ((try? String(contentsOf: answers, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        }

        /// The agent has handled every line written to it so far: it answers them in order.
        func settle(_ session: ClaudeSession) async throws {
            try await session.interrupt()
        }
    }

    @Test func aSessionLaunchesShakesHandsPinsAndStops() async throws {
        let host = try Host()
        defer { host.trip.cleanUp() }
        let (session, transport) = host.session(.launch(host.arguments))
        try await session.start()
        #expect(await transport.failure() == nil)
        #expect(await H.firstEvent(session) == .ready(H.ready))
        // Record 1 is `initialize`, record 2 its reply: the handshake, kept for good.
        let pinned = host.trip.folder.appendingPathComponent("pinned-0000000000000000002.jsonl")
        await H.eventually("the pin") { FileManager.default.fileExists(atPath: pinned.path) }
        #expect(await session.mayCheckpoint)
        // A stop is answered with the exit the broker saw.
        let exit = await session.stop()
        #expect(exit.reason == .requested)
        #expect(await H.allEvents(session).last == .exited(exit))
        await H.eventually("the broker ends") { host.trip.brokers.statuses == [0] }
        #expect(await session.brokerFailure() == nil)
    }

    @Test func anOpenApprovalSurvivesTheHostAndIsAnsweredExactlyOnce() async throws {
        let host = try Host()
        defer { host.trip.cleanUp() }
        // The first host: a message, and the agent asks.
        let (first, launched) = host.session(.launch(host.arguments))
        try await first.start()
        _ = try await first.send(H.input("go", id: R.message))
        let shown = try #require(H.approvals(await H.events(first, until: H.isApproval)).first)
        let agent = try #require(await launched.identity())
        // The app quits. Nothing exits, and nothing was answered.
        await first.detach()
        #expect(!(await H.allEvents(first)).contains { DurableHarness.isExit($0) })
        #expect(kill(agent.pid, 0) == 0)
        #expect(host.answered.isEmpty)

        // The app is back: the same card, still open, and nothing written by the restore.
        let (second, attached) = host.session(.attach(sessionId: RoundTrip.id))
        try await second.start()
        #expect(await attached.identity() == agent)
        #expect(await second.openRequests == [f1])
        let again = try #require(H.approvals(await H.events(second, until: H.isApproval)).first)
        #expect(again == shown)
        #expect(host.answered.isEmpty)
        // The user decides: the agent gets that answer, and its turn ends.
        try await second.answer(f1, with: .deny(message: nil))
        #expect((await H.events(second, until: H.isTurnEnd)).last == .turnEnded(TurnEnd(outcome: .completed, startedByAgent: false)))
        #expect(host.answered.count == 1 && host.answered[0].contains(#""behavior":"deny""#))

        // A repeated answer: refused by the session, and dropped by the broker when the
        // same write reaches it again (a host that crashed before it noted the answer).
        await #expect(throws: AgentFailure.refused("already answered")) { try await second.answer(f1, with: .deny(message: nil)) }
        let line = ClaudeOutbound.deny(requestId: "f1", message: ClaudeSession.defaultDenial).line(requestId: "")
        try await attached.write(line, id: DurableHarness.answerId("f1", line: Self.asked))
        try await host.settle(second)
        #expect(host.answered.count == 1)

        // At rest, with every event taken: the journal may be cut, once.
        await H.eventually("the cut") { await second.checkpoint() }
        #expect(!(await second.checkpoint()))
        await second.detach()

        // A third host finds the session at rest and nothing open. Whether it still knows
        // of the request depends on whether the cut took the journal's segment with it:
        // either way an answer to it is refused, and nothing reaches the agent.
        let (third, _) = host.session(.attach(sessionId: RoundTrip.id))
        try await third.start()
        #expect(await third.openRequests.isEmpty)
        #expect(await third.mayCheckpoint)
        let late = await H.failure { try await third.answer(f1, with: .allow(scope: .once, switchMode: nil)) }
        #expect(late == .refused("already answered") || late == .refused("unknown request"))
        try await host.settle(third)
        let exit = await third.stop()
        #expect(exit.reason == .requested)
        #expect(await H.allEvents(third).last == .exited(exit))
        #expect(host.answered.count == 1)
    }
}
