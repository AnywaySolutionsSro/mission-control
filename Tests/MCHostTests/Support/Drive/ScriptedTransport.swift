import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// An `AgentTransport` that replays an `AgentScript` instead of running a process.
///
/// `start()` runs the script up to its first `expect`; each `write` is checked against that
/// step, and the steps after it run before `write` returns. Sends are delivered in order;
/// `delayMs` only advances `virtualElapsed`, nothing sleeps. A script that reaches its end
/// without `exit` stays "running" until `stop` or `closeInput`, as an idle agent ends on
/// end of input. A mismatch halts the script and, unless `recordsIssues` is false, records
/// a test issue with both lines; later client lines are still recorded.
final class ScriptedTransport: AgentTransport, @unchecked Sendable {
    static let defaultIdentity = ProcessIdentity(pid: 4242, pgid: 4242, startedAt: Date(timeIntervalSince1970: 1_800_000_000))
    /// What `stop` reports when the script had not ended by itself.
    static let requestedExit = AgentExit(status: 0, signal: nil, reason: .requested, stderrTail: "")
    /// What an idle script reports when its input closes.
    static let idleExit = AgentExit(status: 0, signal: nil, reason: .endOfStream, stderrTail: "")

    private let lock = NSLock()
    private let script: AgentScript
    private let startFailure: TransportFailure?
    private let processIdentity: ProcessIdentity
    private let recordsIssues: Bool
    private var state: ReplayState

    /// `recordsIssues: false` keeps a mismatch out of the test's issues; it is still in
    /// `unmetExpectations`. For tests that provoke one without `withKnownIssue`.
    init(
        _ script: AgentScript, startFailure: TransportFailure? = nil, identity: ProcessIdentity = defaultIdentity,
        recordsIssues: Bool = true
    ) {
        self.script = script
        self.startFailure = startFailure
        self.recordsIssues = recordsIssues
        processIdentity = identity
        state = ReplayState(variables: script.variables)
    }

    /// Every client line, decoded; a line that is not JSON is kept as `.string`.
    var written: [JSONValue] { lock.withLock { state.written } }
    /// Every client line as written.
    var writtenRaw: [Data] { lock.withLock { state.writtenRaw } }
    /// Empty when the script ran to its end without a mismatch.
    var unmetExpectations: [String] { lock.withLock { state.failures + pending() } }
    var stopCalls: Int { lock.withLock { state.stopCalls } }
    /// The sum of the `delayMs` of every step delivered.
    var virtualElapsed: Duration { lock.withLock { state.elapsed } }

    func start() throws(TransportFailure) -> AsyncStream<TransportEvent> {
        if let startFailure { throw startFailure }
        let (stream, continuation) = AsyncStream<TransportEvent>.makeStream()
        lock.lock()
        defer { lock.unlock() }
        guard state.continuation == nil else { throw .spawnFailed(errno: EBUSY) }
        state.continuation = continuation
        state.inputOpen = true
        advance()
        return stream
    }

    func write(_ line: Data) async throws(TransportFailure) {
        guard let issue = try receive(line), recordsIssues else { return }
        Issue.record(Comment(rawValue: issue))
    }

    /// Records one client line and runs the script on. Returns the issue to record.
    private func receive(_ line: Data) throws(TransportFailure) -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard state.inputOpen, state.continuation != nil, state.exit == nil else { throw .notRunning }
        let value = (try? JSONDecoder().decode(JSONValue.self, from: line)) ?? .string(String(decoding: line, as: UTF8.self))
        state.written.append(value)
        state.writtenRaw.append(line)
        let issue = consume(value)
        advance()
        return issue
    }

    /// A script that already reached its end exits as an idle agent does at end of input;
    /// one still waiting for a line keeps waiting, so the missing line is reported.
    func closeInput() async {
        lock.withLock {
            state.inputOpen = false
            if !state.halted, state.exit == nil, state.continuation != nil, state.cursor == script.steps.count {
                finish(Self.idleExit)
            }
        }
    }

    func stop(grace: Duration) async -> AgentExit {
        lock.withLock {
            state.stopCalls += 1
            if let exit = state.exit { return exit }
            guard state.continuation != nil else { return Self.requestedExit }
            finish(Self.requestedExit)
            return Self.requestedExit
        }
    }

    func identity() async -> ProcessIdentity? {
        lock.withLock { state.continuation != nil && state.exit == nil ? processIdentity : nil }
    }

    // MARK: Replay (called with the lock held)

    /// Checks one client line against the step it is waiting on. Returns the issue to record.
    private func consume(_ value: JSONValue) -> String? {
        guard !state.halted, state.cursor < script.steps.count else { return nil }
        let number = state.cursor + 1
        let capture: [String: String]
        switch script.steps[state.cursor] {
        case .expect(let raw, let names):
            let pattern = ScriptValues.substitute(raw, state.bindings).0
            guard ScriptMatcher.matches(pattern, value) else {
                return halt("step \(number): expected \(ScriptMatcher.text(pattern)) got \(ScriptMatcher.text(value))")
            }
            capture = names
        case .expectAny(let names):
            capture = names
        default:
            return nil
        }
        for (name, path) in capture.sorted(by: { $0.key < $1.key }) {
            guard let bound = ScriptMatcher.value(at: path, in: value) else {
                return halt("step \(number): capture \(name): no \(path) in \(ScriptMatcher.text(value))")
            }
            state.bindings[name] = bound
        }
        state.cursor += 1
        return nil
    }

    private func halt(_ message: String) -> String {
        state.failures.append(message)
        state.halted = true
        return message
    }

    /// Runs steps until one waits for the client, the script ends, or the process exits.
    private func advance() {
        while !state.halted, state.exit == nil, state.cursor < script.steps.count {
            let number = state.cursor + 1
            switch script.steps[state.cursor] {
            case .expect, .expectAny: return
            case .comment: break
            case .send(let value, let delay):
                let (line, missing) = ScriptValues.substitute(value, state.bindings)
                note(missing, step: number)
                deliver(.line(Data(ScriptMatcher.text(line).utf8)), delayMs: delay)
            case .sendRaw(let text, let delay):
                let (line, missing) = ScriptValues.substitute(text, state.bindings)
                note(missing, step: number)
                deliver(.line(Data(line.utf8)), delayMs: delay)
            case .oversized(let bytes, let delay):
                deliver(.oversizedLine(bytes: bytes), delayMs: delay)
            case .exit(let status, let stderr):
                finish(AgentExit(status: status, signal: nil, reason: status == 0 ? .endOfStream : .crashed, stderrTail: stderr))
            case .signal(let signal, let stderr):
                finish(AgentExit(status: nil, signal: signal, reason: .crashed, stderrTail: stderr))
            }
            state.cursor += 1
        }
    }

    private func note(_ missing: Set<String>, step: Int) {
        state.failures += missing.sorted().map { "step \(step): unbound variable \($0)" }
    }

    private func deliver(_ event: TransportEvent, delayMs: Int) {
        state.elapsed += .milliseconds(delayMs)
        state.continuation?.yield(event)
    }

    private func finish(_ exit: AgentExit) {
        state.exit = exit
        state.continuation?.yield(.exited(exit))
        state.continuation?.finish()
    }

    /// The step the script still waits for, if it did not reach its end.
    private func pending() -> [String] {
        guard !state.halted, state.cursor < script.steps.count else { return [] }
        let number = state.cursor + 1
        switch script.steps[state.cursor] {
        case .expect(let pattern, _):
            return ["step \(number): expected \(ScriptMatcher.text(ScriptValues.substitute(pattern, state.bindings).0)) never written"]
        case .expectAny: return ["step \(number): expected a line, none written"]
        default: return ["step \(number): not reached"]
        }
    }
}

/// The mutable part of a replay, guarded by the transport's lock.
private struct ReplayState {
    var bindings: [String: JSONValue]
    var cursor = 0
    var halted = false
    var inputOpen = false
    var continuation: AsyncStream<TransportEvent>.Continuation?
    var exit: AgentExit?
    var written: [JSONValue] = []
    var writtenRaw: [Data] = []
    var failures: [String] = []
    var stopCalls = 0
    var elapsed = Duration.zero

    init(variables: [String: String]) {
        bindings = variables.mapValues { .string($0) }
    }
}
