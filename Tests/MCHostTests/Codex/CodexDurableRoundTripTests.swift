import Darwin
import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// X5, end to end: a `CodexSession` over a real `BrokerTransport`, a real broker with its
/// socket and journal on a temporary data root (`RoundTrip`), and a `/bin/sh` process that
/// answers as an app-server does. The "app" quits and comes back twice.
@Suite(.realProcesses, .timeLimit(.minutes(3)))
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

    /// How many lines written to the process, in the journal on disk, contain `text`.
    private static func lines(in h: RoundTrip, containing text: String) -> Int {
        (JournalReader.read(directory: h.folder, limits: .init())?.records ?? [])
            .count { $0.direction == .hostToAgent && String(decoding: $0.line, as: UTF8.self).contains(text) }
    }

    /// The write ids of the answers in the journal on disk.
    private static func answerIds(in h: RoundTrip) -> [UUID] {
        (JournalReader.read(directory: h.folder, limits: .init())?.records ?? [])
            .filter { $0.direction == .hostToAgent && String(decoding: $0.line, as: UTF8.self).contains(#""decision""#) }.compactMap(\.id)
    }

    @Test func anAnswerGivenByTwoHostsReachesTheProcessOnce() async throws {
        let h = try RoundTrip()
        defer { h.cleanUp() }
        let launched = h.transport(.launch(h.arguments(Self.agent)))
        let (first, shown) = Self.session(launched)
        try await first.start()
        _ = try await first.send(codexInput("go", id: R.message))
        #expect(await shown.wait { !$0.compactMap(\.codexApproval).isEmpty })
        let request = try #require(shown.approvals.first)
        // The first host answers, and is gone before it could tell anyone.
        try await first.answer(request.id, with: .allow(scope: .once, switchMode: nil))
        await first.detach()
        // The second host finds the answer in the journal: the request is closed, and a
        // decision that is given again is refused, not written.
        let attached = h.transport(.attach(sessionId: RoundTrip.id))
        let (second, restored) = Self.session(attached)
        try await second.start()
        #expect(await second.answeredRequests == [request.id])
        #expect(await second.openRequests.isEmpty)
        await #expect(throws: AgentFailure.refused("already answered")) {
            try await second.answer(request.id, with: .allow(scope: .once, switchMode: nil))
        }
        #expect(await restored.wait { !Self.ended($0).isEmpty })
        #expect(Self.lines(in: h, containing: #""decision""#) == 1)
        #expect(Self.ended(restored.all) == [TurnEnd(outcome: .completed, startedByAgent: false)])
        _ = await second.stop()
    }

    @Test func stoppingWithARequestOpenEndsTheProcessAndWithdrawsIt() async throws {
        let h = try RoundTrip()
        defer { h.cleanUp() }
        let launched = h.transport(.launch(h.arguments(Self.agent)))
        let (session, events) = Self.session(launched)
        try await session.start()
        let process = try #require(await launched.identity())
        _ = try await session.send(codexInput("go"))
        #expect(await events.wait { !$0.compactMap(\.codexApproval).isEmpty })
        let request = try #require(events.approvals.first)
        // The shell agent does not answer the interrupt: the stop goes on after `stopWait`.
        let exit = await session.stop()
        #expect(exit.reason == .requested)
        await events.waitForEnd()
        #expect(events.all.suffix(3) == [
            .approvalCancelled(request.id), .turnEnded(TurnEnd(outcome: .interrupted, startedByAgent: false)), .exited(exit),
        ])
        #expect(await session.brokerFailure() == nil)
        #expect(await codexEventually { kill(process.pid, 0) != 0 })
        // The journal holds the exit: a host that comes later restores a session that ended.
        let late = h.transport(.attach(sessionId: RoundTrip.id))
        let (after, ended) = Self.session(late)
        try await after.start()
        await ended.waitForEnd()
        #expect(ended.all.last == .exited(exit))
        await #expect(throws: AgentFailure.notRunning) { _ = try await after.send(codexInput("more")) }
    }

    /// `cutBeforeTheTurn`: the place of rest before the turn was already cut, so nothing may
    /// be cut while the request is open; otherwise the first cut is at that place, before
    /// the request, and the next finds nothing new.
    @Test(arguments: [false, true]) func aTurnAndItsOpenRequestSurviveTheAppQuittingTwice(cutBeforeTheTurn: Bool) async throws {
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
        // A place of rest before the turn, made explicitly: a request answered at rest (a
        // history page Codex answers with nothing) is the last line handled, and the
        // session notes it as the place the journal may be cut at.
        await #expect(throws: AgentFailure.refused("unreadable answer")) { _ = try await first.history() }
        #expect(await codexEventually { await first.rest.map { $0.seq } == (await first.handledSeq) })
        if cutBeforeTheTurn { #expect(await first.checkpoint()) }
        #expect(try await first.send(codexInput("go", id: R.message)) == .startedTurn)
        #expect(await shown.wait { !$0.compactMap(\.codexApproval).isEmpty })
        let request = try #require(shown.approvals.first)
        // A cut never passes the open request: no place of rest lies beyond it.
        #expect(await first.checkpoint() == !cutBeforeTheTurn)
        #expect(!(await first.checkpoint()))
        let kept = try #require(JournalReader.read(directory: h.folder, limits: .init()))
        #expect(kept.records.contains { String(decoding: $0.line, as: UTF8.self).contains("requestApproval") })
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
        // The client sends its message again, with its id: the process has it, so it is not written again.
        #expect(try await second.send(codexInput("go", id: R.message)) == .startedTurn)
        #expect(Self.lines(in: h, containing: #""method":"turn/start""#) == 1)
        let before = try #require(JournalReader.read(directory: h.folder, limits: .init()))
        #expect(before.records.count { $0.direction == .hostToAgent && String(decoding: $0.line, as: UTF8.self).contains("initialize\"") } == 1)
        // The user answers now. The process goes on and ends the turn, which was the user's.
        try await second.answer(request.id, with: .allow(scope: .once, switchMode: nil))
        #expect(await restored.wait { !Self.ended($0).isEmpty })
        #expect(Self.ended(restored.all) == [TurnEnd(outcome: .completed, startedByAgent: false)])
        await #expect(throws: AgentFailure.refused("already answered")) { try await second.answer(request.id, with: .deny(message: nil)) }
        // The same answer written once more under its id, as a host that never heard the
        // first one arrive would: the broker applies it once.
        let asked = try #require(before.records.first { String(decoding: $0.line, as: UTF8.self).contains("requestApproval") })
        let answerId = CodexSession.derivedId("answer", request.id.raw, CodexSession.digest(of: asked.line))
        #expect(before.records.isEmpty == false && Self.answerIds(in: h) == [answerId])
        try await attached.write(Data(#"{"id":\#(request.id.raw),"result":{"decision":"accept"}}"#.utf8), id: answerId)
        #expect(Self.lines(in: h, containing: #""decision""#) == 1)
        // At rest, and the consumer has everything: the journal is cut. The place of rest is
        // the one after the answered turn, past every record read before the answer (the
        // replay may note an earlier one, before the request, which must not be the cut).
        let lastBefore = before.records.map(\.seq).max() ?? 0
        #expect(await codexEventually { (await second.rest?.seq ?? 0) > lastBefore })
        #expect(await second.checkpoint())
        // The broker has cut it: what is kept is the pinned handshake, and a gap after it. The
        // request is gone with the cut (an earlier cut, before the turn, already left a gap,
        // so the gap alone does not say this cut arrived).
        #expect(await codexEventually {
            guard let journal = JournalReader.read(directory: h.folder, limits: .init()) else { return false }
            return !journal.gaps.isEmpty
                && !journal.records.contains { String(decoding: $0.line, as: UTF8.self).contains("requestApproval") }
        })
        await second.detach()
        await restored.waitForEnd()
        #expect(kill(process.pid, 0) == 0)

        // The app is back again, after the cut: the pinned handshake restores an idle session.
        let again = h.transport(.attach(sessionId: RoundTrip.id))
        let (third, later) = Self.session(again)
        try await third.start()
        #expect(await third.currentTurnId == nil)
        #expect(await third.openRequests.isEmpty)
        // The catalog is published as the restore's events are read: waited for, then once.
        let isCatalog: @Sendable (AgentEvent) -> Bool = { if case .catalog = $0 { true } else { false } }
        #expect(await later.wait { $0.contains(where: isCatalog) })
        #expect(later.all.count(where: isCatalog) == 1)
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
