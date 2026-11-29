import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// Scripts and drivers for engine tests that drive sessions (`EngineHarness`).
enum DriveScripts {
    /// The id of the `n`th session a harness starts. The first is every script's `SESSION`.
    static func sessionId(_ n: Int) -> String {
        "00000000-0000-4000-8000-" + String(repeating: "0", count: 12 - String(n).count) + String(n)
    }

    /// Claude's `initialize` exchange, cut from the recorded turn: the handshake and nothing else.
    static var claudeHandshake: [AgentScript.Step] {
        Array(AgentScript.fixture("claude/turn").steps.prefix(3))
    }

    /// A Claude that completes its handshake, then runs `steps`. With none it takes any
    /// input in silence and stays running.
    static func claude(_ steps: [AgentScript.Step] = []) -> AgentScript {
        AgentScript(steps: claudeHandshake + steps)
    }

    /// Claude completes its handshake and then takes any input in silence. Codex has no
    /// script: engine tests drive it through a `StubAgent`.
    static var idle: [String: AgentScript] {
        ["claude": claude()]
    }

    /// The real drivers over the scripted transports, with short deadlines.
    static let drivers: [AgentKind: ScriptedRuntime.Driver] = [
        .claude: { spec, makeTransport in
            try? ClaudeSession.make(
                spec: spec, makeTransport: makeTransport, clock: { Date() }, requestTimeout: .seconds(20), log: { _ in })
        },
        .codex: { spec, makeTransport in
            CodexSession.make(
                spec: spec, makeTransport: makeTransport, clock: { Date() }, requestTimeout: .seconds(20), log: { _ in })
        },
    ]

    /// A timeline that reads no transcript: only what the engine feeds it.
    static func timeline() -> TimelineService {
        TimelineService(roots: [:], locate: { _ in nil }, makeParser: { _ in FakeParser() }, log: { _ in })
    }

    /// The `system/init` a Claude sends when a turn starts, for conversation `session`.
    static func systemInit(session: String = "${SESSION}", apiKeySource: String = "none") -> AgentScript.Step {
        .send(
            .object([
                "type": "system", "subtype": "init", "cwd": "${CWD}", "session_id": .string(session), "tools": .array([]),
                "mcp_servers": .array([]), "model": "claude-opus-5-5", "permissionMode": "default",
                "apiKeySource": .string(apiKeySource), "claude_code_version": "2.1.332",
                "uuid": "00000000-0000-4000-8000-0000000000b3",
            ]), delayMs: 0)
    }
}

extension SessionInfo {
    /// The same session in another project folder.
    func inProject(_ path: String) -> SessionInfo {
        SessionInfo(
            id: id, name: name, projectPath: path, status: status, lastActivity: lastActivity, task: task, agent: agent,
            permissionMode: permissionMode, needsTerminal: needsTerminal, model: model,
            contextUsedPercent: contextUsedPercent, costUSD: costUSD, trustPrompt: trustPrompt,
            backgroundTasks: backgroundTasks, title: title, drive: drive, restriction: restriction)
    }
}

/// A driver whose every move a test decides: it starts or fails as told, emits what the
/// test yields, and counts what the engine asks of it.
final class StubAgent: AgentSession, @unchecked Sendable {
    struct Calls: Equatable {
        var starts = 0
        var stops = 0
        var sends: [String] = []
        var answers: [ApprovalAnswer] = []
        var histories = 0
    }

    static let stopped = AgentExit(status: 0, signal: nil, reason: .requested, stderrTail: "")

    let events: AsyncStream<AgentEvent>
    private let continuation: AsyncStream<AgentEvent>.Continuation
    private let lock = NSLock()
    private var counted = Calls()
    private var gate: CheckedContinuation<Void, Never>?
    private var entered = false

    var startFailure: AgentFailure?
    var sendFailure: AgentFailure?
    var answerFailure: AgentFailure?
    /// `nil`: the driver has no history.
    var past: [TimelineItem]?
    /// What `start` emits once it succeeds.
    var greeting: [AgentEvent] = []
    /// `start` waits until `release()`.
    var holdsStart = false
    /// `stop` never returns.
    var hangsOnStop = false

    init() {
        (events, continuation) = AsyncStream<AgentEvent>.makeStream()
    }

    var calls: Calls { lock.withLock { counted } }
    var startEntered: Bool { lock.withLock { entered } }

    func emit(_ event: AgentEvent) {
        continuation.yield(event)
        if case .exited = event { continuation.finish() }
    }

    func release() {
        lock.withLock { gate }?.resume()
    }

    func start() async throws(AgentFailure) {
        lock.withLock {
            counted.starts += 1
            entered = true
        }
        if holdsStart {
            await withCheckedContinuation { waiting in lock.withLock { gate = waiting } }
        }
        if let startFailure { throw startFailure }
        greeting.forEach(emit)
    }

    func send(_ input: AgentInput) async throws(AgentFailure) -> SendReceipt {
        if let sendFailure { throw sendFailure }
        lock.withLock { counted.sends.append(input.text) }
        return .startedTurn
    }

    func cancelInput(_ clientId: UUID) async throws(AgentFailure) {}
    func interrupt() async throws(AgentFailure) {}

    func answer(_ id: AgentRequestID, with answer: ApprovalAnswer) async throws(AgentFailure) {
        if let answerFailure { throw answerFailure }
        lock.withLock { counted.answers.append(answer) }
    }

    func apply(_ change: SessionSettingsChange) async throws(AgentFailure) {}
    func perform(_ command: SessionCommand) async throws(AgentFailure) -> CommandOutput { throw .unsupported("stub") }
    func searchFiles(_ query: String) async throws(AgentFailure) -> [FileMatch] { [] }

    func history() async throws(AgentFailure) -> [TimelineItem] {
        lock.withLock { counted.histories += 1 }
        guard let past else { throw .unsupported("no history") }
        return past
    }

    func stop() async -> AgentExit {
        lock.withLock { counted.stops += 1 }
        if hangsOnStop {
            try? await Task.sleep(for: .seconds(3_600))
        }
        emit(.exited(Self.stopped))
        return Self.stopped
    }
}

/// Hands out stub drivers in the order sessions are launched, and keeps each.
final class StubDrivers: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [StubAgent]
    private var given: [StubAgent] = []

    init(_ stubs: [StubAgent]) {
        waiting = stubs
    }

    var launched: [StubAgent] { lock.withLock { given } }

    /// Every agent is driven by the next stub; a launch past the last one gets no driver.
    var drivers: [AgentKind: ScriptedRuntime.Driver] {
        let next: ScriptedRuntime.Driver = { [self] _, _ in
            lock.withLock {
                guard !waiting.isEmpty else { return nil }
                given.append(waiting.removeFirst())
                return given.last
            }
        }
        return [.claude: next, .codex: next]
    }
}
