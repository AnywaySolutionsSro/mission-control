import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// A transport that attached to an app-server that was already running: it has a replay, and
/// its live side is a `CodexHandTransport` the test writes by hand.
final class CodexReplayedTransport: ReplayingTransport, @unchecked Sendable {
    let live = CodexHandTransport()
    private let past: TransportReplay?
    private let lock = NSLock()
    private var asked = 0
    private var held: Bool
    private var holding: [CheckedContinuation<Void, Never>] = []

    /// With `held`, `replay()` does not return until `release()` or `stop`.
    init(_ past: TransportReplay?, held: Bool = false) {
        self.past = past
        self.held = held
    }

    /// What was written, without the lists a session reads again after a restore
    /// (`CodexRestore.rereads`): those say nothing about what a test did.
    var written: [JSONValue] { live.written.filter { !CodexRestore.isReread($0) } }
    /// Every line that was written.
    var allWritten: [JSONValue] { live.written }
    var stopCalls: Int { live.stopCalls }
    /// How often the replay was asked for.
    var replayCalls: Int { lock.withLock { asked } }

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
final class CodexSetClock: @unchecked Sendable {
    private let lock = NSLock()
    private var now: Date

    init(_ now: Date) {
        self.now = now
    }

    func read() -> Date { lock.withLock { now } }
    func set(_ date: Date) { lock.withLock { now = date } }
}

/// What the Codex restore tests share: journals, replayed sessions and the same lines fed live.
enum CodexRestore {
    typealias H = CodexHarness

    /// The clock of a restored session: no record of any journal here has this time.
    static let hostTime = Date(timeIntervalSince1970: 1_900_000_000)
    static let message = UUID(uuidString: "00000000-0000-4000-8000-0000000000a1") ?? UUID()
    static let fixtures = ["idle", "mid-turn", "open-approval", "answered-approval", "exited"].map { "codex/journal-\($0)" }
    /// The journals of a session whose folder Codex does not trust.
    static let untrusted: Set = ["codex/journal-idle"]
    /// The JSON-RPC id of the approval in the approval journals, as an `AgentRequestID`.
    static let approval = AgentRequestID(raw: "0")

    /// The lists a session reads again once it is restored, when the journal says they changed.
    static let rereads = CodexHarness.listRereads

    static func isReread(_ line: JSONValue) -> Bool {
        CodexHarness.isListReread(line)
    }

    /// When the record numbered `seq` was journaled.
    static func time(_ seq: Int64) -> Date {
        Date(timeIntervalSince1970: 1_800_000_000 + Double(seq))
    }

    static func record(_ seq: Int64, _ direction: JournalRecord.Direction = .agentToHost, _ value: JSONValue) -> JournalRecord {
        JournalRecord(seq: seq, direction: direction, at: time(seq), id: nil, line: Data(ScriptMatcher.text(value).utf8))
    }

    /// A journal fixture as the reader of a broker's folder reads it: `.journal` files are in
    /// the journal's own format.
    static func replay(_ fixture: String) -> TransportReplay {
        do {
            let url = AgentScript.fixtureFolder.appendingPathComponent(fixture + ".journal")
            let scan = JournalFileScan.parse(try Data(contentsOf: url), floor: 1, limits: JournalLimits())
            if scan.corrupt || scan.records.isEmpty { Issue.record("journal \(fixture): a line is not an entry") }
            return TransportReplay(records: scan.records, gaps: [], drops: scan.drops, exit: scan.exit?.exit)
        } catch {
            Issue.record("journal \(fixture): \(error)")
            return TransportReplay(records: [], gaps: [], exit: nil)
        }
    }

    /// `fixture`'s records, then `more` numbered after them.
    static func replay(
        _ fixture: String, then more: [(JournalRecord.Direction, JSONValue)], gaps: [ClosedRange<Int64>] = [],
        drops: [JournalDrop] = [], exit: AgentExit? = nil
    ) -> TransportReplay {
        let past = replay(fixture)
        let last = past.records.last?.seq ?? 0
        let added = more.enumerated().map { record(last + Int64($0.offset) + 1, $0.element.0, $0.element.1) }
        return TransportReplay(records: past.records + added, gaps: gaps, drops: drops, exit: exit ?? past.exit)
    }

    /// The first `count` records of a fixture: the handshake of the trusted journals is 18 long.
    static func head(_ fixture: String, _ count: Int) -> [JournalRecord] {
        Array(replay(fixture).records.prefix(count))
    }

    static func make(
        replay fixture: String, folderTrusted: Bool? = nil, mode: PermissionMode = .rules, timeout: Duration = .seconds(30),
        log: CodexLog = CodexLog()
    ) -> (CodexSession, CodexReplayedTransport) {
        make(replay: replay(fixture), folderTrusted: folderTrusted ?? !untrusted.contains(fixture), mode: mode, timeout: timeout, log: log)
    }

    static func make(
        replay: TransportReplay?, folderTrusted: Bool = true, mode: PermissionMode = .rules,
        conversation: AgentLaunchSpec.Conversation? = nil, held: Bool = false, timeout: Duration = .seconds(30),
        log: CodexLog = CodexLog()
    ) -> (CodexSession, CodexReplayedTransport) {
        let transport = CodexReplayedTransport(replay, held: held)
        let session = CodexSession(
            spec: H.spec(folderTrusted: folderTrusted, mode: mode, conversation: conversation), transport: transport,
            clock: { hostTime }, requestTimeout: timeout, writeTimeout: .milliseconds(500), stopWait: .milliseconds(20),
            log: { log.add($0) })
        return (session, transport)
    }

    /// Every event of a session, read to the end of its stream.
    static func allEvents(_ session: CodexSession) async -> [AgentEvent] {
        var events: [AgentEvent] = []
        for await event in session.events { events.append(event) }
        return events
    }

    /// Every event of a session restored from `replay` and then stopped.
    static func events(replay: TransportReplay, folderTrusted: Bool = true, mode: PermissionMode = .rules) async throws -> [AgentEvent] {
        let (session, transport) = make(replay: replay, folderTrusted: folderTrusted, mode: mode)
        transport.live.silence()
        try await session.start()
        _ = await session.stop()
        return await allEvents(session)
    }

    static func events(replay fixture: String) async throws -> [AgentEvent] {
        try await events(replay: replay(fixture), folderTrusted: !untrusted.contains(fixture))
    }

    // MARK: The same lines, live

    /// What marks that every line before it was read: it changes nothing in the session.
    private static let mark: JSONValue = ["method": "warning", "params": ["message": "octopod-mark"]]
    private static let marked = AgentEvent.notice(.warning("octopod-mark"))

    /// Every event of a session that lived through `fixture`'s records as they happened, and
    /// was then stopped. An `out` record is a line the session must write, by itself or
    /// because of a call made here; an `in` record is a line of app-server, read at the
    /// record's time.
    static func events(live fixture: String) async throws -> [AgentEvent] {
        let past = replay(fixture)
        let transport = CodexHandTransport()
        transport.silence()
        let clock = CodexSetClock(hostTime)
        let session = CodexSession(
            spec: H.spec(folderTrusted: !untrusted.contains(fixture)), transport: transport, clock: { clock.read() },
            requestTimeout: .seconds(30), writeTimeout: .milliseconds(500), stopWait: .milliseconds(20), log: { _ in })
        let events = CodexEvents(session.events)
        var calls: [Task<Void, any Error>] = []
        var marks = 0
        var compared = 0
        var lastRead: JSONValue?
        for record in past.records {
            clock.set(record.at)
            let line = try JSONDecoder().decode(JSONValue.self, from: record.line)
            if record.direction == .agentToHost {
                transport.feed(line)
                transport.feed(mark)
                marks += 1
                let expected = marks
                #expect(await events.wait { $0.count { $0 == marked } == expected }, "line \(record.seq) was not read")
                // The catalog follows the last read's answer, at that record's time.
                if let lastRead, line["id"] == lastRead {
                    #expect(await events.wait { $0.contains { if case .catalog = $0 { true } else { false } } })
                }
            } else {
                if line["method"] == "skills/list" { lastRead = line["id"] }
                calls += try await call(for: line, on: session)
                // The session's writes, in order, are the journal's `out` records.
                let index = compared
                compared += 1
                #expect(await codexEventually { transport.written.count > index }, "record \(record.seq) was not written")
                #expect(transport.written.dropFirst(index).first == line, "record \(record.seq) is not what the session writes")
            }
        }
        if let exit = past.exit {
            transport.end(exit)
        } else {
            for call in calls { try await call.value }
        }
        _ = await session.stop()
        await events.waitForEnd()
        return events.all.filter { $0 != marked }
    }

    /// The call that makes a session write `line`. One that waits for app-server's answer
    /// runs in a task of its own. A line of the handshake is written by `start()` itself.
    private static func call(for line: JSONValue, on session: CodexSession) async throws -> [Task<Void, any Error>] {
        switch line["method"]?.stringValue {
        case "initialize":
            return [Task { try await session.start() }]
        case "turn/start", "turn/steer":
            let key = line["method"] == "turn/start" ? "clientUserMessageId" : "clientId"
            let id = try #require(line["params"]?[key]?.stringValue.flatMap(UUID.init(uuidString:)))
            let text = ScriptMatcher.value(at: "params.input.0.text", in: line)?.stringValue ?? ""
            return [Task { _ = try await session.send(codexInput(text, id: id)) }]
        case nil:
            let id = try #require(JSONRPCID.decode(line["id"]).flatMap(CodexEventMapper.requestKey))
            let answer: ApprovalAnswer = line["result"]?["decision"] == "accept" ? .allow(scope: .once, switchMode: nil) : .deny(message: nil)
            try await session.answer(AgentRequestID(raw: id), with: answer)
            return []
        default:
            return []
        }
    }
}

/// A transport over a script that keeps a journal of every line, as a session's broker
/// does: what the agent wrote (`in`), what was written to it (`out`), a line that was too
/// long, and the exit. Numbers start at 1 and the record numbered N has `CodexRestore.time(N)`.
final class CodexJournalingTransport: AgentTransport, @unchecked Sendable {
    private let inner: ScriptedTransport
    private let lock = NSLock()
    private var kept: [JournalEntry] = []

    init(_ script: AgentScript) {
        inner = ScriptedTransport(script)
    }

    var entries: [JournalEntry] { lock.withLock { kept } }

    /// The journal as a broker writes it: JSON Lines.
    var journal: Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return entries.reduce(into: Data()) { data, entry in
            data.append((try? encoder.encode(entry)) ?? Data())
            data.append(UInt8(ascii: "\n"))
        }
    }

    private func keep(_ make: (Int64) -> JournalEntry) {
        lock.withLock { kept.append(make(Int64(kept.count) + 1)) }
    }

    func start() throws(TransportFailure) -> AsyncStream<TransportEvent> {
        let lines = try inner.start()
        let (stream, output) = AsyncStream<TransportEvent>.makeStream()
        Task {
            for await event in lines {
                switch event {
                case .line(let data):
                    keep { .record(JournalRecord(seq: $0, direction: .agentToHost, at: CodexRestore.time($0), id: nil, line: data)) }
                case .oversizedLine(let bytes): keep { .dropped(JournalDrop(seq: $0, bytes: bytes), at: CodexRestore.time($0)) }
                case .exited(let exit): keep { .exit(exit, seq: $0, at: CodexRestore.time($0)) }
                }
                output.yield(event)
            }
            output.finish()
        }
        return stream
    }

    func write(_ line: Data) async throws(TransportFailure) {
        keep { seq in
            let id = UUID(uuidString: String(format: "00000000-0000-4000-8000-00000000d%03d", Int(seq)))
            return .record(JournalRecord(seq: seq, direction: .hostToAgent, at: CodexRestore.time(seq), id: id, line: line))
        }
        try await inner.write(line)
    }

    func closeInput() async { await inner.closeInput() }
    func stop(grace: Duration) async -> AgentExit { await inner.stop(grace: grace) }
    func identity() async -> ProcessIdentity? { await inner.identity() }
}

/// Lines of app-server's, as the restore and durable tests feed and journal them.
enum CodexLines {
    static func note(_ method: String, _ params: JSONValue) -> JSONValue {
        ["method": .string(method), "params": params]
    }

    /// An agent message of `turn`, complete.
    static func message(_ id: String, _ text: String, turn: String, thread: String = CodexHarness.thread) -> JSONValue {
        note("item/completed", [
            "item": ["type": "agentMessage", "id": .string(id), "text": .string(text)], "threadId": .string(thread), "turnId": .string(turn),
        ])
    }

    static func turnEnd(_ turn: String = "turn-1", status: String = "completed") -> JSONValue {
        note("turn/completed", ["threadId": .string(CodexHarness.thread), "turn": ["id": .string(turn), "status": .string(status)]])
    }

    static func turnStart(_ turn: String) -> JSONValue {
        note("turn/started", ["threadId": .string(CodexHarness.thread), "turn": ["id": .string(turn), "status": "inProgress"]])
    }

    /// A command approval of `turn`.
    static func ask(_ id: Int, turn: String = "turn-1", command: String = "ls") -> JSONValue {
        ["id": .number(Double(id)), "method": "item/commandExecution/requestApproval", "params": [
            "threadId": .string(CodexHarness.thread), "turnId": .string(turn), "itemId": "exec-9", "kind": "command",
            "command": .string(command), "cwd": .string(CodexHarness.cwd), "availableDecisions": ["accept", "decline"],
        ]]
    }

    /// A `turn/steer` an earlier host wrote for `message`.
    static func steer(_ id: Int, _ message: UUID) -> JSONValue {
        ["id": .number(Double(id)), "method": "turn/steer", "params": [
            "threadId": .string(CodexHarness.thread), "expectedTurnId": "turn-1", "clientUserMessageId": .string(message.uuidString.lowercased()),
        ]]
    }

    /// From now on the hand transport answers `method` with `result`, and nothing else by itself.
    static func answerOnly(_ transport: CodexHandTransport, _ method: String, with result: JSONValue) {
        transport.silence()
        transport.onWrite { line in
            guard line["method"]?.stringValue == method, let id = line["id"] else { return nil }
            transport.feed(["id": id, "result": result])
            return nil
        }
    }

    /// The turn events among `events`.
    static func turns(_ events: [AgentEvent]) -> [AgentEvent] {
        events.filter {
            switch $0 {
            case .turnStarted, .turnEnded: true
            default: false
            }
        }
    }

    /// The trusted handshake (18 records), then `tail` numbered from `from`, with the
    /// numbers between as a gap.
    static func cut(after head: Int = 18, of fixture: String = "codex/journal-mid-turn", from: Int64 = 101, _ tail: [JSONValue]) -> TransportReplay {
        let kept = CodexRestore.head(fixture, head)
        let added = tail.enumerated().map { CodexRestore.record(from + Int64($0.offset), .agentToHost, $0.element) }
        return TransportReplay(records: kept + added, gaps: [Int64(head + 1)...(from - 1)], exit: nil)
    }
}
