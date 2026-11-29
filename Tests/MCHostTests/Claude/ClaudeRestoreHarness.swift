import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// A transport that attached to a process that was already running: it has a replay, and its
/// live side is a `HandTransport` the test writes by hand.
final class ReplayedTransport: ReplayingTransport, @unchecked Sendable {
    let live = HandTransport()
    private let past: TransportReplay?
    private let lock = NSLock()
    private var asked = 0
    private var held = false
    private var holding: [CheckedContinuation<Void, Never>] = []

    /// With `held`, `replay()` does not return until `release()` or `stop`.
    init(_ past: TransportReplay?, held: Bool = false) {
        self.past = past
        self.held = held
    }

    var written: [JSONValue] { live.written }
    var stopCalls: Int { live.stopCalls }
    /// How often the replay was asked for.
    var replayCalls: Int { lock.withLock { asked } }

    func send(_ json: String) { live.send(json) }

    func release() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            held = false
            defer { holding = [] }
            return holding
        }
        for waiter in waiting { waiter.resume() }
    }

    func replay() async -> TransportReplay? {
        await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
            let waits = lock.withLock { () -> Bool in
                asked += 1
                if held { holding.append(waiter) }
                return held
            }
            if !waits { waiter.resume() }
        }
        return past
    }

    func start() throws(TransportFailure) -> AsyncStream<TransportEvent> { try live.start() }
    func write(_ line: Data) async throws(TransportFailure) { try await live.write(line) }
    func closeInput() async { await live.closeInput() }

    func stop(grace: Duration) async -> AgentExit {
        release()
        return await live.stop(grace: grace)
    }

    func identity() async -> ProcessIdentity? { nil }
}

/// A clock that shows what the test last set.
final class SetClock: @unchecked Sendable {
    private let lock = NSLock()
    private var now: Date

    init(_ now: Date) {
        self.now = now
    }

    func read() -> Date { lock.withLock { now } }
    func set(_ date: Date) { lock.withLock { now = date } }
}

/// Events as a consumer task collects them, for a test that must look while the stream runs.
final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [AgentEvent] = []

    var events: [AgentEvent] { lock.withLock { seen } }

    func add(_ event: AgentEvent) {
        lock.withLock { seen.append(event) }
    }

    func count(of event: AgentEvent) -> Int {
        lock.withLock { seen.count { $0 == event } }
    }
}

/// What the restore tests share: journals, replayed sessions and the same lines fed live.
enum RestoreHarness {
    typealias H = SessionHarness

    static let sid = "00000000-0000-4000-8000-000000000001"
    static let message = UUID(uuidString: "00000000-0000-4000-8000-0000000000a1")!
    /// The clock of a restored session: no record of any journal here has this time.
    static let hostTime = Date(timeIntervalSince1970: 1_900_000_000)
    static let second = UUID(uuidString: "00000000-0000-4000-8000-0000000000a2")!
    static let fixtures = ["idle", "mid-turn", "open-approval", "answered-approval", "exited", "cancelled-message"]
        .map { "claude/journal-\($0)" }

    static let initialize = #"{"request":{"subtype":"initialize"},"request_id":"octopod_1","type":"control_request"}"#
    static let initialized =
        #"{"type":"control_response","response":{"subtype":"success","request_id":"octopod_1","response":\#(H.reply)}}"#
    static let result = #"{"type":"result","subtype":"success","is_error":false,"result":"done","session_id":"\#(sid)"}"#

    /// When the record numbered `seq` was journaled.
    static func time(_ seq: Int64) -> Date {
        Date(timeIntervalSince1970: 1_800_000_000 + Double(seq))
    }

    static func record(_ seq: Int64, _ direction: JournalRecord.Direction = .agentToHost, _ json: String) -> JournalRecord {
        JournalRecord(seq: seq, direction: direction, at: time(seq), id: nil, line: Data(json.utf8))
    }

    /// The two records every journal begins with, then `more`, numbered from 3.
    static func journal(_ more: [(JournalRecord.Direction, String)] = []) -> [JournalRecord] {
        let all = [(JournalRecord.Direction.hostToAgent, initialize), (.agentToHost, initialized)] + more
        return all.enumerated().map { record(Int64($0.offset) + 1, $0.element.0, $0.element.1) }
    }

    static func initLine(key: String = "none", session: String = sid) -> String {
        #"{"type":"system","subtype":"init","cwd":"/tmp/octopod-scripted","session_id":"\#(session)","mcp_servers":[],"#
            + #""model":"claude-opus-5-5","permissionMode":"default","apiKeySource":"\#(key)","claude_code_version":"2.1.332"}"#
    }

    static func userLine(_ text: String = "go", id: UUID = message) -> String {
        #"{"message":{"content":"\#(text)","role":"user"},"parent_tool_use_id":null,"type":"user","uuid":"\#(id.uuidString.lowercased())"}"#
    }

    static func lifecycle(_ state: String, id: UUID = message) -> String {
        #"{"type":"command_lifecycle","command_uuid":"\#(id.uuidString.lowercased())","state":"\#(state)"}"#
    }

    static func cancel(_ request: String, id: UUID = message) -> String {
        #"{"request":{"message_uuid":"\#(id.uuidString.lowercased())","subtype":"cancel_async_message"},"request_id":"\#(request)","type":"control_request"}"#
    }

    static func answer(_ request: String, _ body: String = "{}") -> String {
        #"{"type":"control_response","response":{"subtype":"success","request_id":"\#(request)","response":\#(body)}}"#
    }

    static func compacted(_ uuid: String) -> String {
        #"{"type":"system","subtype":"compact_boundary","uuid":"\#(uuid)"}"#
    }

    static func request(_ id: String, subtype: String = "can_use_tool", more: String = #","tool_name":"Bash","input":{"command":"echo hi"}"#) -> String {
        #"{"type":"control_request","request_id":"\#(id)","request":{"subtype":"\#(subtype)"\#(more)}}"#
    }

    /// A journal fixture as the reader of a broker's folder reads it: `.journal` files are
    /// in the journal's own format.
    static func replay(_ fixture: String) -> TransportReplay {
        do {
            let scan = JournalFileScan.parse(try ClaudeFixtures.data(fixture + ".journal"), floor: 1, limits: JournalLimits())
            if scan.corrupt || scan.records.isEmpty { Issue.record("journal \(fixture): a line is not an entry") }
            return TransportReplay(records: scan.records, gaps: [], drops: scan.drops, exit: scan.exit?.exit)
        } catch {
            Issue.record("journal \(fixture): \(error)")
            return TransportReplay(records: [], gaps: [], exit: nil)
        }
    }

    static func make(
        replay fixture: String, timeout: Duration = .seconds(30), log: SessionLog = SessionLog()
    ) -> (ClaudeSession, ReplayedTransport) {
        make(replay: replay(fixture), timeout: timeout, log: log)
    }

    static func make(
        replay: TransportReplay?, held: Bool = false, timeout: Duration = .seconds(30), log: SessionLog = SessionLog()
    ) -> (ClaudeSession, ReplayedTransport) {
        let transport = ReplayedTransport(replay, held: held)
        let clock = SetClock(hostTime)
        let session = ClaudeSession(
            spec: H.spec(), transport: transport, clock: { clock.read() }, requestTimeout: timeout,
            writeTimeout: .milliseconds(200), stopWait: .milliseconds(20), log: { log.add($0) })
        return (session, transport)
    }

    /// Every event of a session restored from `replay` and then stopped.
    static func events(replay: TransportReplay) async throws -> [AgentEvent] {
        let (session, _) = make(replay: replay)
        try await session.start()
        _ = await session.stop()
        return await H.allEvents(session)
    }

    static func events(replay fixture: String) async throws -> [AgentEvent] {
        try await events(replay: replay(fixture))
    }

    // MARK: The same lines, live

    /// What marks that every line before it was read: it changes nothing in the session.
    private static let mark = #"{"type":"auth_status","isAuthenticating":true}"#
    private static let marked = AgentEvent.notice(.authRequired)

    /// Every event of a session that lived through `fixture`'s records as they happened, and
    /// was then stopped. An `out` record is a call on the session, and what the session then
    /// writes must be that record's line; an `in` record is a line of the process, read at
    /// the record's time.
    static func events(live fixture: String) async throws -> [AgentEvent] {
        try await events(live: replay(fixture))
    }

    static func events(live past: TransportReplay) async throws -> [AgentEvent] {
        let transport = HandTransport()
        let clock = SetClock(hostTime)
        let session = ClaudeSession(
            spec: H.spec(), transport: transport, clock: { clock.read() }, requestTimeout: .seconds(30),
            writeTimeout: .milliseconds(200), stopWait: .milliseconds(20), log: { _ in })
        let log = EventLog()
        let reading = Task {
            for await event in session.events { log.add(event) }
        }
        var calls: [Task<Void, any Error>] = []
        var marks = 0
        for record in past.records {
            clock.set(record.at)
            let line = try JSONDecoder().decode(JSONValue.self, from: record.line)
            if record.direction == .agentToHost {
                transport.send(String(decoding: record.line, as: UTF8.self))
                transport.send(mark)
                marks += 1
                let expected = marks
                await H.eventually("line \(record.seq) read") { log.count(of: marked) == expected }
            } else {
                let before = transport.written.count
                calls += try await call(for: line, on: session)
                await H.eventually("record \(record.seq) written") { transport.written.count == before + 1 }
                #expect(transport.written.last == line, "record \(record.seq) is not what the session writes")
            }
        }
        for call in calls { try await call.value }
        if let exit = past.exit {
            transport.output.yield(.exited(exit))
            transport.output.finish()
        }
        _ = await session.stop()
        await reading.value
        return log.events.filter { $0 != marked }
    }

    /// The call that makes a session write `line`. One that waits for the process's answer
    /// runs in a task of its own.
    private static func call(for line: JSONValue, on session: ClaudeSession) async throws -> [Task<Void, any Error>] {
        switch (line["type"]?.stringValue, line["request"]?["subtype"]?.stringValue) {
        case ("control_request", "initialize"):
            return [Task { try await session.start() }]
        case ("control_request", "cancel_async_message"):
            let id = try #require(line["request"]?["message_uuid"]?.stringValue.flatMap(UUID.init(uuidString:)))
            return [Task { try await session.cancelInput(id) }]
        case ("control_request", "set_model"):
            let model = line["request"]?["model"]?.stringValue ?? ""
            return [Task { try await session.apply(.model(model)) }]
        case ("user", _):
            let id = try #require(line["uuid"]?.stringValue.flatMap(UUID.init(uuidString:)))
            _ = try await session.send(H.input(line["message"]?["content"]?.stringValue ?? "", id: id))
        case ("control_response", _):
            let id = line["response"]?["request_id"]?.stringValue ?? ""
            try await session.answer(AgentRequestID(raw: id), with: .allow(scope: .once, switchMode: nil))
        default:
            Issue.record("no call writes \(line)")
        }
        return []
    }
}
