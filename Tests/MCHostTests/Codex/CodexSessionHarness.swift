import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// A clock the Codex session tests move by hand. With `step`, every reading also moves it on.
final class CodexClock: @unchecked Sendable {
    private let lock = NSLock()
    private var now = CodexMapping.t0
    private var step: TimeInterval

    init(step: TimeInterval = 0) {
        self.step = step
    }

    func read() -> Date {
        lock.withLock {
            defer { now += step }
            return now
        }
    }

    func advance(by seconds: TimeInterval) {
        lock.withLock { now += seconds }
    }

    /// From now on every read is `seconds` later than the one before.
    func step(by seconds: TimeInterval) {
        lock.withLock { step = seconds }
    }
}

/// What a session logged.
final class CodexLog: @unchecked Sendable {
    private let lock = NSLock()
    private var written: [String] = []

    var lines: [String] { lock.withLock { written } }

    func add(_ line: String) {
        lock.withLock { written.append(line) }
    }
}

/// A transport over a script that can refuse a write, as a real one does for a line that is
/// too long or a process that is going away. A refused line never reaches the script.
final class CodexRefusingTransport: AgentTransport, @unchecked Sendable {
    let inner: ScriptedTransport
    private let lock = NSLock()
    private var refusal: (@Sendable (JSONValue) -> TransportFailure?)?
    private var hangs: (@Sendable (JSONValue) -> Bool)?
    private var refusedLines = 0

    init(_ script: AgentScript) {
        inner = ScriptedTransport(script)
    }

    /// Lines refused so far.
    var refused: Int { lock.withLock { refusedLines } }

    /// From now on a line `refusal` names a failure for is not written. `nil` writes everything again.
    func refuse(_ refusal: (@Sendable (JSONValue) -> TransportFailure?)?) {
        lock.withLock { self.refusal = refusal }
    }

    /// From now on the write of a line `hangs` picks never returns. `nil` lets every write return again.
    func hang(_ hangs: (@Sendable (JSONValue) -> Bool)?) {
        lock.withLock { self.hangs = hangs }
    }

    func start() throws(TransportFailure) -> AsyncStream<TransportEvent> { try inner.start() }

    func write(_ line: Data) async throws(TransportFailure) {
        let value = (try? JSONDecoder().decode(JSONValue.self, from: line)) ?? .null
        if lock.withLock({ hangs })?(value) == true, let failure = await CodexHarness.never() { throw failure }
        let failure = lock.withLock { () -> TransportFailure? in
            guard let failure = refusal?(value) else { return nil }
            refusedLines += 1
            return failure
        }
        if let failure { throw failure }
        try await inner.write(line)
    }

    func closeInput() async { await inner.closeInput() }
    func stop(grace: Duration) async -> AgentExit { await inner.stop(grace: grace) }
    func identity() async -> ProcessIdentity? { await inner.identity() }
}

/// Reads a session's events as they come, so a test can look at them while the session runs.
final class CodexEvents: @unchecked Sendable {
    /// How long `wait` looks before it gives up: a hang limit, never a timing assertion.
    static let hangLimit: Duration = .seconds(120)

    private let lock = NSLock()
    private var seen: [AgentEvent] = []
    private var ended = false
    private var reader: Task<Void, Never>?

    init(_ stream: AsyncStream<AgentEvent>) {
        reader = Task { [weak self] in
            for await event in stream {
                self?.lock.withLock { self?.seen.append(event) }
            }
            self?.lock.withLock { self?.ended = true }
        }
    }

    var all: [AgentEvent] { lock.withLock { seen } }
    var finished: Bool { lock.withLock { ended } }

    var approvals: [ApprovalRequest] { all.compactMap(\.codexApproval) }
    var notices: [AgentNotice] {
        all.compactMap { if case .notice(let notice) = $0 { notice } else { nil } }
    }
    var turnEnds: [TurnEnd] {
        all.compactMap { if case .turnEnded(let end) = $0 { end } else { nil } }
    }

    /// True once `condition` holds for the events read so far.
    @discardableResult
    func wait(_ condition: @Sendable ([AgentEvent]) -> Bool) async -> Bool {
        await codexEventually { condition(self.all) }
    }

    /// True once the stream ended.
    @discardableResult
    func waitForEnd() async -> Bool {
        await codexEventually { self.finished }
    }

    /// Stops reading: the session sees its consumer cancel.
    func cancel() {
        reader?.cancel()
    }
}

/// Polls until `condition` holds; false after `CodexEvents.hangLimit`.
func codexEventually(_ condition: @Sendable () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + CodexEvents.hangLimit
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(2))
    }
    return await condition()
}

/// One `CodexSession` over a script, with everything a test looks at.
struct CodexHarness {
    static let thread = AgentScript.defaultVariables["SESSION"] ?? ""
    static let cwd = AgentScript.defaultVariables["CWD"] ?? ""
    static let executable = "/opt/codex/bin/codex"
    /// The lists a session reads again by itself: after a turn that ran a command, when an
    /// MCP sign-in completed, and after a restore.
    static let listRereads: Set = ["thread/backgroundTerminals/list", "mcpServerStatus/list"]

    static func isListReread(_ line: JSONValue) -> Bool {
        line["method"]?.stringValue.map(listRereads.contains) ?? false
    }
    /// The scripted folder does not exist on disk: mentions are named under it without a
    /// look at the file. `CodexAttachmentsTests` checks the real reader against a real folder.
    static let namedOnly = CodexFiles(mentions: { mentions, folder, _ in
        .success(mentions.map { folder + "/" + ($0.path ?? "") })
    })
    /// How many lines a start writes, in a folder Codex trusts and in one it does not:
    /// `initialize`, `initialized`, `account/read`, (`config/read`,) the thread, four reads.
    static let trustedStartLines = 9
    static let untrustedStartLines = 8

    /// The fixtures of a whole start in a folder Codex trusts, and in one it does not.
    static let trustedStart = ["codex/handshake-trusted", "codex/handshake-reads"]
    static let untrustedStart = ["codex/handshake", "codex/handshake-reads"]

    let session: CodexSession
    let transport: CodexRefusingTransport
    let clock: CodexClock
    let log: CodexLog
    let events: CodexEvents

    var written: [JSONValue] { transport.inner.written }
    /// The last line written, not counting the lists the session reads again by itself
    /// (`CodexHarness.isListReread`). A test that checks what an action wrote reads this:
    /// such a read can be written right after the action, in a task of its own.
    var lastAsked: JSONValue? { written.last { !Self.isListReread($0) } }
    var methods: [String?] { written.map { $0["method"]?.stringValue } }
    /// True while the session wrote nothing but its (trusted) start.
    var wroteOnlyTheStart: Bool { written.count == Self.trustedStartLines }

    static func spec(
        folderTrusted: Bool = true, mode: PermissionMode = .rules, conversation: AgentLaunchSpec.Conversation? = nil,
        model: String? = nil, effort: String? = nil, environment: [String: String] = ["PATH": "/usr/bin:/bin"],
        extraDirectories: [String] = [], lastAppliedPolicy: CodexPolicy? = nil
    ) -> AgentLaunchSpec {
        let spec = AgentLaunchSpec(
            sessionId: "s1", agent: .codex, executable: URL(fileURLWithPath: executable),
            workingDirectory: URL(fileURLWithPath: cwd), conversation: conversation ?? .new(id: thread), mode: mode,
            model: model, effort: effort, extraDirectories: extraDirectories, folderTrusted: folderTrusted, environment: environment,
            lastAppliedPolicy: lastAppliedPolicy)
        HomeGuard.assertIsolated(spec)
        return spec
    }

    /// A `config/read` result whose user layer and merged table both hold `projects` (path → trust level).
    static func trustRead(_ projects: [String: String], layer: String = "user", disabled: JSONValue = .null) -> JSONValue {
        let table = JSONValue.object(projects.mapValues { ["trust_level": .string($0)] })
        return [
            "config": ["projects": table], "origins": [:],
            "layers": [["name": ["type": .string(layer)], "version": "v", "config": ["projects": table], "disabledReason": disabled]],
        ]
    }

    /// A write that never returns, as into the full pipe of a process that stopped reading.
    static func never() async -> TransportFailure? {
        try? await Task.sleep(for: .seconds(3_600))
        return .notRunning
    }

    /// The steps of several fixtures, one after another, then `more`.
    static func script(_ fixtures: [String], then more: [AgentScript.Step] = []) -> AgentScript {
        AgentScript(steps: fixtures.flatMap { AgentScript.fixture($0).steps } + more)
    }

    /// A session that has not started, over `fixtures` and then `more`.
    static func make(
        _ fixtures: [String], then more: [AgentScript.Step] = [], folderTrusted: Bool = true, mode: PermissionMode = .rules,
        conversation: AgentLaunchSpec.Conversation? = nil, model: String? = nil, effort: String? = nil,
        clock: CodexClock = CodexClock(), requestTimeout: Duration = .seconds(30), writeTimeout: Duration = .seconds(10),
        stopWait: Duration = .seconds(5), hooksEnabled: Bool = true, files: CodexFiles = namedOnly
    ) -> CodexHarness {
        let transport = CodexRefusingTransport(script(fixtures, then: more))
        let log = CodexLog()
        let session = CodexSession(
            spec: spec(folderTrusted: folderTrusted, mode: mode, conversation: conversation, model: model, effort: effort),
            transport: transport, clock: { clock.read() }, requestTimeout: requestTimeout, writeTimeout: writeTimeout,
            stopWait: stopWait, hooksEnabled: hooksEnabled, files: files, log: { log.add($0) })
        return CodexHarness(session: session, transport: transport, clock: clock, log: log, events: CodexEvents(session.events))
    }

    /// A started session: the handshake for the folder's trust, then `fixtures` and `more`.
    static func started(
        _ fixtures: [String] = [], then more: [AgentScript.Step] = [], folderTrusted: Bool = true, mode: PermissionMode = .rules,
        model: String? = nil, effort: String? = nil, clock: CodexClock = CodexClock(), writeTimeout: Duration = .seconds(10),
        stopWait: Duration = .seconds(5), files: CodexFiles = namedOnly
    ) async throws -> CodexHarness {
        let harness = make(
            (folderTrusted ? trustedStart : untrustedStart) + fixtures, then: more, folderTrusted: folderTrusted, mode: mode,
            model: model, effort: effort, clock: clock, writeTimeout: writeTimeout, stopWait: stopWait, files: files)
        try await harness.session.start()
        return harness
    }

    /// The first approval the session showed, once it has one.
    func approval(_ index: Int = 0) async throws -> ApprovalRequest {
        await events.wait { $0.compactMap(\.codexApproval).count > index }
        return try #require(events.approvals.dropFirst(index).first)
    }

    /// The last line written with this JSON-RPC id that is an answer, not a request.
    func answer(to id: Int) -> JSONValue? {
        written.last { $0["id"] == .number(Double(id)) && $0["method"] == nil }
    }
}

func codexInput(_ text: String, queue: Bool = false, mentions: [Mention] = [], id: UUID = UUID()) -> AgentInput {
    AgentInput(clientId: id, text: text, mentions: mentions, queueForNextTurn: queue)
}

/// Script steps written inline, for cases no fixture holds.
enum CodexStep {
    static func expect(_ method: String) -> AgentScript.Step {
        .expect(["method": .string(method)], capture: ["id": "id"])
    }

    static func reply(_ result: JSONValue) -> AgentScript.Step {
        .send(["id": "${id}", "result": result], delayMs: 0)
    }

    static func error(_ code: Int, _ message: String) -> AgentScript.Step {
        .send(["id": "${id}", "error": ["code": .number(Double(code)), "message": .string(message)]], delayMs: 0)
    }

    static func note(_ method: String, _ params: JSONValue) -> AgentScript.Step {
        .send(["method": .string(method), "params": params], delayMs: 0)
    }

    static func ask(_ id: JSONValue, _ method: String, _ params: JSONValue) -> AgentScript.Step {
        .send(["id": id, "method": .string(method), "params": params], delayMs: 0)
    }

    /// `turn/start` answered with turn `id`, and its `turn/started`.
    static func turnStarts(_ id: String = "turn-1") -> [AgentScript.Step] {
        [
            expect("turn/start"), reply(["turn": ["id": .string(id), "status": "inProgress", "items": []]]),
            note("turn/started", ["threadId": .string(CodexHarness.thread), "turn": ["id": .string(id), "status": "inProgress"]]),
        ]
    }

    static func turnEnds(_ id: String = "turn-1", status: String = "completed") -> AgentScript.Step {
        note("turn/completed", ["threadId": .string(CodexHarness.thread), "turn": ["id": .string(id), "status": .string(status)]])
    }

    /// A command approval for `item` in `turn`.
    static func command(
        _ id: JSONValue, item: String = "exec-1", turn: String = "turn-1", decisions: JSONValue? = ["accept", "decline"],
        _ more: [String: JSONValue] = [:]
    ) -> AgentScript.Step {
        var params: [String: JSONValue] = [
            "threadId": .string(CodexHarness.thread), "turnId": .string(turn), "itemId": .string(item), "kind": "command",
            "command": "/bin/zsh -lc 'touch b.txt'", "cwd": .string(CodexHarness.cwd),
        ]
        params["availableDecisions"] = decisions
        return ask(id, "item/commandExecution/requestApproval", .object(params.merging(more) { _, new in new }))
    }
}

/// A transport whose output the test writes by hand. It answers the handshake by itself,
/// can fail a write after doing something first, and its stream can end without `exited`.
final class CodexHandTransport: AgentTransport, @unchecked Sendable {
    typealias Hook = @Sendable (JSONValue) async -> TransportFailure?

    private let lock = NSLock()
    private var lines: [JSONValue] = []
    private var stops = 0
    private var hook: Hook?
    private var answers = true
    private let stream: AsyncStream<TransportEvent>
    private let output: AsyncStream<TransportEvent>.Continuation

    init() {
        (stream, output) = AsyncStream<TransportEvent>.makeStream()
    }

    var written: [JSONValue] { lock.withLock { lines } }
    /// The last line written that is not a list the session reads again by itself.
    var lastAsked: JSONValue? { written.last { !CodexHarness.isListReread($0) } }
    var stopCalls: Int { lock.withLock { stops } }

    /// Runs before a line is written; a failure it returns fails that write.
    func onWrite(_ hook: Hook?) {
        lock.withLock { self.hook = hook }
    }

    /// From now on no request is answered.
    func silence() {
        lock.withLock { answers = false }
    }

    /// One line from the agent.
    func feed(_ value: JSONValue) {
        output.yield(.line(Data(ScriptMatcher.text(value).utf8)))
    }

    /// The stream ends, with `exit` as its last event or without one.
    func end(_ exit: AgentExit? = nil) {
        if let exit { output.yield(.exited(exit)) }
        output.finish()
    }

    func start() throws(TransportFailure) -> AsyncStream<TransportEvent> { stream }

    func write(_ line: Data) async throws(TransportFailure) {
        let value = (try? JSONDecoder().decode(JSONValue.self, from: line)) ?? .null
        if let failure = await lock.withLock({ hook })?(value) { throw failure }
        lock.withLock { lines.append(value) }
        guard lock.withLock({ answers }), let id = value["id"], let method = value["method"]?.stringValue else { return }
        feed(["id": id, "result": Self.result(of: method)])
        if method == "turn/start" {
            feed(["method": "turn/started", "params": ["threadId": .string(CodexHarness.thread), "turn": ["id": "turn-1"]]])
        }
        // As app-server does: an interrupted turn ends at once.
        if method == "turn/interrupt", let turn = value["params"]?["turnId"] {
            feed(["method": "turn/completed", "params": ["turn": ["id": turn, "status": "interrupted"]]])
        }
    }

    /// What a healthy app-server answers each request with, cut to what the session reads.
    private static func result(of method: String) -> JSONValue {
        switch method {
        case "initialize": ["userAgent": "octopod/0.172.0"]
        case "account/read": ["account": ["type": "chatgpt"]]
        case "config/read": CodexHarness.trustRead([CodexHarness.cwd: "trusted"])
        case "thread/start": ["thread": ["id": .string(CodexHarness.thread)], "model": "gpt-6.2-astra", "sandbox": ["type": "workspaceWrite"]]
        case "turn/start": ["turn": ["id": "turn-1"]]
        default: [:]
        }
    }

    func closeInput() async {}

    /// What `stop` reports: how the "process" ended.
    static let stoppedExit = AgentExit(status: 0, signal: nil, reason: .requested, stderrTail: "", lost: 2)

    func stop(grace: Duration) async -> AgentExit {
        lock.withLock { stops += 1 }
        end(Self.stoppedExit)
        return Self.stoppedExit
    }

    func identity() async -> ProcessIdentity? { nil }

    /// A started session over a hand transport, in a trusted folder.
    static func started(
        clock: CodexClock = CodexClock(), requestTimeout: Duration = .seconds(30), writeTimeout: Duration = .seconds(10),
        stopWait: Duration = .seconds(5)
    ) async throws -> (CodexSession, CodexHandTransport, CodexEvents, CodexLog) {
        let transport = CodexHandTransport()
        let log = CodexLog()
        let session = CodexSession(
            spec: CodexHarness.spec(), transport: transport, clock: { clock.read() }, requestTimeout: requestTimeout,
            writeTimeout: writeTimeout, stopWait: stopWait, log: { log.add($0) })
        let events = CodexEvents(session.events)
        try await session.start()
        return (session, transport, events, log)
    }
}
