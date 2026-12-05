import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// A clock tests move by hand. With `step`, every reading also moves it on by that much.
final class SessionClock: @unchecked Sendable {
    private let lock = NSLock()
    private var now = MapperHarness.t0
    private let step: TimeInterval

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
}

/// What a session logged.
final class SessionLog: @unchecked Sendable {
    private let lock = NSLock()
    private var written: [String] = []

    var lines: [String] { lock.withLock { written } }

    func add(_ line: String) {
        lock.withLock { written.append(line) }
    }
}

/// A transport over a script that can refuse a write, as a real one does for a line that is
/// too long or a process that is going away. A refused line never reaches the script.
final class RefusingTransport: AgentTransport, @unchecked Sendable {
    let inner: ScriptedTransport
    private let refusal: @Sendable (JSONValue) -> TransportFailure?

    init(_ script: AgentScript, refusal: @escaping @Sendable (JSONValue) -> TransportFailure?) {
        inner = ScriptedTransport(script)
        self.refusal = refusal
    }

    func start() throws(TransportFailure) -> AsyncStream<TransportEvent> { try inner.start() }

    func write(_ line: Data) async throws(TransportFailure) {
        let value = (try? JSONDecoder().decode(JSONValue.self, from: line)) ?? .null
        if let failure = refusal(value) { throw failure }
        try await inner.write(line)
    }

    func closeInput() async { await inner.closeInput() }
    func stop(grace: Duration) async -> AgentExit { await inner.stop(grace: grace) }
    func identity() async -> ProcessIdentity? { await inner.identity() }
}

/// A transport whose output the test writes by hand, and whose stream can end without `exited`.
/// Once `block()` was called a write does not return until `stop`, as with a process that no
/// longer reads its input.
final class HandTransport: AgentTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [JSONValue] = []
    private var stops = 0
    private var writes = 0
    private var blocked = false
    private var stuck: [CheckedContinuation<Void, Never>] = []
    private let stream: AsyncStream<TransportEvent>
    let output: AsyncStream<TransportEvent>.Continuation

    init() {
        (stream, output) = AsyncStream<TransportEvent>.makeStream()
    }

    var written: [JSONValue] { lock.withLock { lines } }
    var stopCalls: Int { lock.withLock { stops } }
    /// Every write the session started, finished or not.
    var writeCalls: Int { lock.withLock { writes } }

    func start() throws(TransportFailure) -> AsyncStream<TransportEvent> { stream }

    /// Writes started and not finished.
    var stuckWrites: Int { lock.withLock { stuck.count } }

    func block() {
        lock.withLock { blocked = true }
    }

    /// One line of output, as the process would write it.
    func send(_ json: String) {
        output.yield(.line(Data(json.utf8)))
    }

    func write(_ line: Data) async throws(TransportFailure) {
        let value = (try? JSONDecoder().decode(JSONValue.self, from: line)) ?? .null
        await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
            let isBlocked = lock.withLock { () -> Bool in
                writes += 1
                if blocked { stuck.append(waiter) } else { lines.append(value) }
                return blocked
            }
            if !isBlocked { waiter.resume() }
        }
        if lock.withLock({ blocked }) { throw .notRunning }
    }

    func closeInput() async {}

    func stop(grace: Duration) async -> AgentExit {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            stops += 1
            defer { stuck = [] }
            return stuck
        }
        for waiter in waiting { waiter.resume() }
        output.yield(.exited(ScriptedTransport.requestedExit))
        output.finish()
        return ScriptedTransport.requestedExit
    }

    func identity() async -> ProcessIdentity? { nil }
}

/// What the `ClaudeSession` tests share: specs, scripted sessions and ways to read events.
enum SessionHarness {
    static let sid = "00000000-0000-4000-8000-000000000001"
    static let cwd = "/tmp/octopod-scripted"
    static let model = "claude-opus-5-5"
    static let ready = AgentReady(conversationId: sid, model: model, mode: .rules, cliVersion: "2.1.332", subscription: "Claude Ultra")
    static let first = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
    static let second = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!

    /// The `initialize` reply every inline script answers with unless it gives its own.
    static let reply = #"{"commands":[],"agents":[],"models":[],"account":{"subscriptionType":"Claude Ultra","apiProvider":"firstParty"},"claude_code_version":"2.1.332","current_permission_mode":"default"}"#
    static let expectInitialize = #"{"expect":{"type":"control_request","request":{"subtype":"initialize"}},"capture":{"rid":"request_id"}}"#
    static let expectUser = #"{"expect":{"type":"user"},"capture":{"u1":"uuid"}}"#
    static let expectAny = #"{"expectAny":true}"#

    static func spec(
        mode: PermissionMode = .rules, conversation: AgentLaunchSpec.Conversation = .new(id: sid), model: String? = model,
        environment: [String: String] = [:]
    ) -> AgentLaunchSpec {
        AgentLaunchSpec(
            sessionId: "s1", agent: .claude, executable: URL(fileURLWithPath: "/tmp/octopod-scripted/bin/claude"),
            workingDirectory: URL(fileURLWithPath: cwd), conversation: conversation, mode: mode, model: model, effort: nil,
            extraDirectories: [], folderTrusted: true, environment: environment)
    }

    static func input(_ text: String, id: UUID = first, queue: Bool = false) -> AgentInput {
        AgentInput(clientId: id, text: text, mentions: [], queueForNextTurn: queue)
    }

    /// A session over a fixture such as `claude/turn`. `strict: false` when the test answers
    /// otherwise than the recording did.
    static func make(
        _ fixture: String, spec: AgentLaunchSpec = spec(), clock: SessionClock = SessionClock(),
        timeout: Duration = .seconds(30), log: SessionLog = SessionLog(), strict: Bool = true
    ) -> (ClaudeSession, ScriptedTransport) {
        make(AgentScript.fixture(fixture), spec: spec, clock: clock, timeout: timeout, log: log, strict: strict)
    }

    static func make(
        _ script: AgentScript, spec: AgentLaunchSpec = spec(), clock: SessionClock = SessionClock(),
        timeout: Duration = .seconds(30), log: SessionLog = SessionLog(), strict: Bool = true
    ) -> (ClaudeSession, ScriptedTransport) {
        // Not strict: the test leaves the script on purpose, and a mismatch is no issue.
        let transport = ScriptedTransport(script, recordsIssues: strict)
        return (session(transport, spec: spec, clock: clock, timeout: timeout, log: log), transport)
    }

    static func session(
        _ transport: any AgentTransport, spec: AgentLaunchSpec = spec(), clock: SessionClock = SessionClock(),
        timeout: Duration = .seconds(30), writeTimeout: Duration = .seconds(10), stopWait: Duration = .seconds(5),
        log: SessionLog = SessionLog()
    ) -> ClaudeSession {
        ClaudeSession(
            spec: spec, transport: transport, clock: { clock.read() }, requestTimeout: timeout, writeTimeout: writeTimeout,
            stopWait: stopWait, log: { log.add($0) })
    }

    /// A session over a hand-driven transport, started: the test answers `initialize` itself.
    static func started(
        _ transport: HandTransport, clock: SessionClock = SessionClock(), writeTimeout: Duration = .milliseconds(40),
        stopWait: Duration = .milliseconds(60), log: SessionLog = SessionLog()
    ) async throws -> ClaudeSession {
        let session = session(transport, clock: clock, writeTimeout: writeTimeout, stopWait: stopWait, log: log)
        let starting = Task { try await session.start() }
        await eventually("initialize") { transport.written.count == 1 }
        let id = transport.written.first?["request_id"]?.stringValue ?? ""
        transport.send(#"{"type":"control_response","response":{"subtype":"success","request_id":"\#(id)","response":\#(reply)}}"#)
        try await starting.value
        return session
    }

    /// A bare `system/init` line of the scripted conversation, for a hand-driven transport.
    static let handInit = #"{"type":"system","subtype":"init","session_id":"\#(sid)","permissionMode":"default","apiKeySource":"none","mcp_servers":[]}"#

    /// A script that answers `initialize` with `reply` and goes on with `steps`.
    static func script(reply: String = reply, _ steps: [String] = []) -> AgentScript {
        let hello = #"{"send":{"type":"control_response","response":{"subtype":"success","request_id":"${rid}","response":\#(reply)}}}"#
        return lines([expectInitialize, hello] + steps)
    }

    static func lines(_ steps: [String]) -> AgentScript {
        do {
            return try AgentScript(jsonLines: steps.joined(separator: "\n"))
        } catch {
            Issue.record("script: \(error)")
            return AgentScript(steps: [])
        }
    }

    static func send(_ json: String) -> String { #"{"send":\#(json)}"# }

    static func initLine(key: String = "none", mode: String = "default", session: String = "${SESSION}") -> String {
        send(
            #"{"type":"system","subtype":"init","cwd":"${CWD}","session_id":"\#(session)","mcp_servers":[],"model":"claude-opus-5-5","#
                + #""permissionMode":"\#(mode)","apiKeySource":"\#(key)","claude_code_version":"2.1.332"}"#)
    }

    static func canUseTool(_ id: String, tool: String = "Bash", input: String = #"{"command":"echo hi"}"#, more: String = "") -> String {
        send(#"{"type":"control_request","request_id":"\#(id)","request":{"subtype":"can_use_tool","tool_name":"\#(tool)","input":\#(input)\#(more)}}"#)
    }

    static func elicitation(_ id: String, more: String) -> String {
        send(#"{"type":"control_request","request_id":"\#(id)","request":{"subtype":"elicitation","mcp_server_name":"example-server","message":"Fill this in"\#(more)}}"#)
    }

    /// Events up to and including the first that `isLast` accepts; all of them if none does.
    static func events(_ session: ClaudeSession, until isLast: (AgentEvent) -> Bool) async -> [AgentEvent] {
        var seen: [AgentEvent] = []
        for await event in session.events {
            seen.append(event)
            if isLast(event) { break }
        }
        return seen
    }

    /// Every event to the end of the stream.
    static func allEvents(_ session: ClaudeSession) async -> [AgentEvent] {
        await events(session) { _ in false }
    }

    static func firstEvent(_ session: ClaudeSession) async -> AgentEvent? {
        await events(session) { _ in true }.first
    }

    static func isApproval(_ event: AgentEvent) -> Bool {
        if case .approval = event { true } else { false }
    }

    static func isTurnEnd(_ event: AgentEvent) -> Bool {
        if case .turnEnded = event { true } else { false }
    }

    static func isTurnStart(_ event: AgentEvent) -> Bool {
        if case .turnStarted = event { true } else { false }
    }

    static func approvals(_ events: [AgentEvent]) -> [ApprovalRequest] {
        events.compactMap { if case .approval(let request) = $0 { request } else { nil } }
    }

    static func warnings(_ events: [AgentEvent]) -> [String] {
        events.compactMap { if case .notice(.warning(let code)) = $0 { code } else { nil } }
    }

    /// Waits, a millisecond at a time, for something another task does. Fails after 10 s.
    static func eventually(_ what: Comment, _ condition: @Sendable () async -> Bool) async {
        for _ in 0..<10_000 {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(1))
        }
        Issue.record("never happened: \(what)")
    }

    /// The failure `body` throws, or nil.
    static func failure(_ body: @Sendable () async throws -> Void) async -> AgentFailure? {
        do {
            try await body()
            return nil
        } catch {
            return error as? AgentFailure
        }
    }
}
