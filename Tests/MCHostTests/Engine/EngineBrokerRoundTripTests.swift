import Darwin
import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// I6 over the real pieces: `HostEngine` drives a real `ClaudeSession` over a real
/// `BrokerTransport` to a real broker (B2's `BrokerMain`, in this process), its socket and
/// its journal on a temporary data root. The agent is a `/bin/sh` script that speaks just
/// enough of the protocol; it never is a real `claude`.
@Suite(.realProcesses, .timeLimit(.minutes(2)))
struct EngineBrokerRoundTripTests {
    private static let id = RoundTrip.id
    private static let result = #"{"type":"result","subtype":"success","is_error":false,"result":"done","session_id":"\#(id)"}"#
    private static let script = #"""
        n=0
        while IFS= read -r l; do
          case "$l" in
            *'"subtype":"initialize"'*)
              printf '%s\n' "$l" >> 'SEEN'
              rid=${l#*'"request_id":"'}; rid=${rid%%'"'*}
              printf '%s\n' '{"type":"control_response","response":{"subtype":"success","request_id":"'"$rid"'","response":REPLY}}' ;;
            *'"type":"user"'*)
              printf '%s\n' 'NAMED'
              printf '%s\n' 'INIT'
              printf '%s\n' 'SAID'
              printf '%s\n' 'ASKED' ;;
            *'"type":"control_response"'*)
              printf '%s\n' "$l" >> 'ANSWERS'
              printf '%s\n' 'RESULT' ;;
            *'"type":"control_request"'*)
              rid=${l#*'"request_id":"'}; rid=${rid%%'"'*}
              printf '%s\n' '{"type":"control_response","response":{"subtype":"success","request_id":"'"$rid"'","response":{}}}' ;;
          esac
        done
        """#

    /// Two hosts' worth of engine around one real broker root.
    private struct Rig {
        let trip: RoundTrip
        let rig: DurableRig
        let answers: URL
        let seen: URL

        init() throws {
            trip = try RoundTrip()
            rig = try DurableRig(sessionId: EngineBrokerRoundTripTests.id)
            answers = trip.root.url.appendingPathComponent("answers.txt")
            seen = trip.root.url.appendingPathComponent("seen.txt")
        }

        var arguments: BrokerArguments {
            trip.arguments(EngineBrokerRoundTripTests.script
                .replacingOccurrences(of: "REPLY", with: SessionHarness.reply)
                .replacingOccurrences(of: "NAMED", with: RestoreHarness.lifecycle("started", id: EngineBrokerRoundTripTests.message))
                .replacingOccurrences(of: "INIT", with: RestoreHarness.initLine(session: EngineBrokerRoundTripTests.id))
                .replacingOccurrences(of: "SAID", with: EngineBrokerRoundTripTests.said)
                .replacingOccurrences(
                    of: "ASKED", with: RestoreHarness.request("f1", more: #","tool_name":"Bash","input":{"command":"git push origin main"}"#))
                .replacingOccurrences(of: "RESULT", with: EngineBrokerRoundTripTests.result)
                .replacingOccurrences(of: "ANSWERS", with: answers.path)
                .replacingOccurrences(of: "SEEN", with: seen.path))
        }

        /// The real drivers over the real brokers of the trip's root.
        var runtime: AgentRuntime {
            let (trip, arguments, paths) = (trip, arguments, trip.paths)
            let brokers = BrokerRuntime(
                transport: { id, _, use, _ in trip.transport(use == .launch ? .launch(arguments) : .attach(sessionId: id)) },
                scan: { await trip.scanner.report() }, scanSession: { await trip.scanner.scan(sessionId: $0) },
                terminate: { _ in false },
                isHeld: { id in (try? paths.folder(id)).map(BrokerScanner.isLocked) ?? false },
                removeFolder: { BrokerRuntime.removeFolder(of: $0, in: paths) })
            return AgentRuntime(
                makeTransport: { _ in NoTransport() },
                makeSession: { spec, make in
                    try? ClaudeSession.make(spec: spec, makeTransport: make, clock: { Date() }, requestTimeout: .seconds(20), log: { _ in })
                },
                clock: { Date() }
            ).brokered(by: brokers)
        }

        func lines(_ url: URL) -> [String] {
            ((try? String(contentsOf: url, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        }

        func cleanUp() {
            rig.cleanup()
            trip.cleanUp()
        }
    }

    private static let message = UUID(uuidString: "00000000-0000-4000-8000-0000000000a1")!
    /// What the agent says in the turn: in its stream (and so in the journal) and in its transcript.
    private static let said =
        #"{"type":"assistant","message":{"id":"msg_01","type":"message","role":"assistant","content":[{"type":"text","text":"on it"}]},"parent_tool_use_id":null,"uuid":"00000000-0000-4000-8000-0000000000b1"}"#

    /// The CLI's transcript of the conversation: an earlier turn (before this process), then
    /// the same turn the journal holds, as `claude` writes them, under the agents' home.
    private static func transcript(home: String, cwd: String, now: Date) throws {
        let file = try #require(ClaudeTranscriptPath.resolve(cwd: cwd, sessionId: id, home: home))
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let stamp = { (date: Date) in ISO8601DateFormatter.string(from: date, timeZone: .gmt, formatOptions: [.withInternetDateTime, .withFractionalSeconds]) }
        func record(_ type: String, _ uuid: String, _ at: Date, _ message: String) -> String {
            #"{"parentUuid":null,"isSidechain":false,"userType":"external","cwd":"\#(cwd)","sessionId":"\#(id)","version":"2.1.332","type":"\#(type)","uuid":"\#(uuid)","timestamp":"\#(stamp(at))","message":\#(message)}"#
        }
        let old = Date(timeIntervalSince1970: 1_700_000_000)
        let lines = [
            record("user", "old-u", old, #"{"role":"user","content":"an earlier question"}"#),
            record("assistant", "old-a", old + 1, #"{"id":"msg_00","role":"assistant","type":"message","content":[{"type":"text","text":"an earlier answer"}]}"#),
            record("user", message.uuidString.lowercased(), now, #"{"role":"user","content":"go"}"#),
            record("assistant", "00000000-0000-4000-8000-0000000000b1", now, #"{"id":"msg_01","role":"assistant","type":"message","content":[{"type":"text","text":"on it"}]}"#),
        ]
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: file)
    }

    @Test func aSessionAndItsOpenApprovalSurviveTheHostOverARealBroker() async throws {
        let r = try Rig()
        defer { r.cleanUp() }
        let first = try await r.rig.host(runtime: r.runtime)
        let id = try await r.rig.startSession(on: first)
        #expect(id == Self.id)
        let session = try #require(try r.rig.store.sessions().first)
        _ = try await first.engine.ensureRunning(session).send(
            AgentInput(clientId: Self.message, text: "go", mentions: [], queueForNextTurn: false))
        #expect(await eventually { r.rig.pendingDecisions().count == 1 }, "\(r.rig.lines.all)")
        let pending = try #require(r.rig.pendingDecisions().first)
        let before = await r.rig.timelineIds(id, on: first)

        // The app quits: the broker and the agent run on.
        await first.engine.detachSessions()
        #expect(r.trip.brokers.statuses.isEmpty)

        // Meanwhile the CLI's transcript holds an earlier turn and this one.
        try Self.transcript(home: r.rig.base.appendingPathComponent("home").path, cwd: r.rig.project, now: Date())

        // The app is back: the same card, the conversation once, and no second handshake.
        let second = try await r.rig.host(runtime: r.runtime)
        #expect(r.rig.pendingDecisions().map(\.id) == [pending.id])
        #expect(r.rig.status(id) == .waitingOnMe)
        // The earlier turn comes from the transcript, this one from the journal: each once, in order.
        let after = await r.rig.timelineIds(id, on: second)
        // The assistant's text is named alike in both (`msg_…:tN`): history is cut there.
        #expect(after == ["old-u", "msg_00:t0", Self.message.uuidString.lowercased()] + before, "\(after)")
        #expect(Set(after).count == after.count)
        #expect(r.lines(r.seen).count == 1)
        #expect(r.lines(r.answers).isEmpty)

        // Answered once, and the turn ends.
        #expect(await second.engine.handle(.decide(id: pending.id, verdict: .deny, message: "no")) == [])
        #expect(await eventually { r.lines(r.answers).count == 1 })
        #expect(r.lines(r.answers).first?.contains(#""behavior":"deny""#) == true)
        #expect(await eventually { r.rig.status(id) == .idle })

        // Ending the session stops its broker and removes its journal.
        #expect(await second.engine.handle(.retire(sessionId: id)) == [])
        #expect(await eventually { !FileManager.default.fileExists(atPath: r.trip.folder.path) })
        #expect(r.lines(r.answers).count == 1)
    }

    @Test func aJournalWhoseBrokerDiedWithoutAnExitIsCollectedThroughTheRealRestore() async throws {
        // A broker that was killed: its journal (mid-turn, no exit) and no socket, no lock.
        let trip = try RoundTrip()
        defer { trip.cleanUp() }
        let id = RestoreHarness.sid
        let rig = try DurableRig(sessionId: id)
        defer { rig.cleanup() }
        let first = try await rig.host()
        #expect(try await rig.startSession(on: first) == id)
        let folder = try trip.paths.folder(id)
        try FileManager.default.createDirectory(at: trip.paths.agents, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let segment = folder.appendingPathComponent(JournalFileName(stream: .essential, seq: 1).name)
        try ClaudeFixtures.data("claude/journal-mid-turn.journal").write(to: segment)
        chmod(segment.path, 0o600)
        let paths = trip.paths
        let brokers = BrokerRuntime(
            transport: { id, _, _, _ in trip.transport(.attach(sessionId: id)) },
            scan: { await trip.scanner.report() }, scanSession: { await trip.scanner.scan(sessionId: $0) },
            terminate: { _ in false },
            isHeld: { id in (try? paths.folder(id)).map(BrokerScanner.isLocked) ?? false },
            removeFolder: { BrokerRuntime.removeFolder(of: $0, in: paths) })
        let runtime = AgentRuntime(
            makeTransport: { _ in NoTransport() },
            makeSession: { spec, make in
                try? ClaudeSession.make(spec: spec, makeTransport: make, clock: { Date() }, requestTimeout: .seconds(20), log: { _ in })
            },
            clock: { Date() }
        ).brokered(by: brokers)
        let second = try await rig.host(runtime: runtime)
        // The journal was read through the restore (its rows are shown once), the driver let
        // go without an exit, and the collection ended the session and deleted the folder.
        #expect(rig.status(id) == .interrupted)
        let rows = await rig.timelineIds(id, on: second)
        #expect(rows.count > 1)
        #expect(Set(rows).count == rows.count)
        #expect(rows.last?.hasPrefix(LiveTimeline.noticePrefix) == true)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(await !second.engine.isUnreachable(id))
    }
}
