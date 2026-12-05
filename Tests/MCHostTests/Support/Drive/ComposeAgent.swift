import Foundation
import MCProtocol
import Synchronization
@testable import MCHost

/// A driver for the composer, command and lifecycle tests: it records every message,
/// command, setting and search the engine hands it, answers as the test sets, and emits
/// what the test yields. It never runs a process.
final class ComposeAgent: AgentSession, @unchecked Sendable {
    struct Calls: Equatable {
        var starts = 0
        var stops = 0
        var inputs: [AgentInput] = []
        var cancels: [UUID] = []
        var interrupts = 0
        var applied: [SessionSettingsChange] = []
        var performed: [SessionCommand] = []
        var searches: [String] = []
    }

    static let stopped = AgentExit(status: 0, signal: nil, reason: .requested, stderrTail: "")

    let events: AsyncStream<AgentEvent>
    private let continuation: AsyncStream<AgentEvent>.Continuation
    private let state = Mutex(Calls())

    /// Set by `ComposeDrivers` from the launch, as a real driver reports its conversation.
    var conversation: String?
    var mode = PermissionMode.rules
    /// The CLI version its `ready` reports.
    var version: String? = "2.1.332"
    /// What `start` emits after its `ready`.
    var greeting: [AgentEvent] = []
    var receipt = SendReceipt.startedTurn
    var sendFailure: AgentFailure?
    /// `start` throws this.
    var startFailure: AgentFailure?
    /// As a driver under a broker: a `notRunning` send may still have landed.
    var durable = false
    var cancelFailure: AgentFailure?
    var interruptFailure: AgentFailure?
    /// `apply` throws this for any change of the listed kind ("mode", "model", "effort").
    var applyFailures: [String: AgentFailure] = [:]
    /// Runs while `apply` is under way: a test changes the world meanwhile.
    var duringApply: (@Sendable () async -> Void)?
    var outputs: [SessionCommand.Name: CommandOutput] = [:]
    var performFailure: AgentFailure?
    var matches: [FileMatch] = []
    var searchFailure: AgentFailure?
    /// Events emitted while `send` runs, before it returns.
    var duringSend: [AgentEvent] = []
    /// Awaited inside `send`, after the input is recorded: holds a send under way.
    var sendGate: (@Sendable () async -> Void)?
    /// Runs while `send` is under way.
    var whileSending: (@Sendable () async -> Void)?

    init() {
        (events, continuation) = AsyncStream<AgentEvent>.makeStream()
    }

    var calls: Calls { state.withLock { $0 } }

    func emit(_ event: AgentEvent) {
        continuation.yield(event)
        if case .exited = event { continuation.finish() }
    }

    func start() async throws(AgentFailure) {
        state.withLock { $0.starts += 1 }
        if let startFailure { throw startFailure }
        emit(.ready(AgentReady(conversationId: conversation ?? "", model: "opus", mode: mode, cliVersion: version, subscription: "max")))
        greeting.forEach(emit)
    }

    func send(_ input: AgentInput) async throws(AgentFailure) -> SendReceipt {
        state.withLock { $0.inputs.append(input) }
        await sendGate?()
        duringSend.forEach(emit)
        await whileSending?()
        if let sendFailure { throw sendFailure }
        return receipt
    }

    func cancelInput(_ clientId: UUID) async throws(AgentFailure) {
        state.withLock { $0.cancels.append(clientId) }
        if let cancelFailure { throw cancelFailure }
    }

    func interrupt() async throws(AgentFailure) {
        state.withLock { $0.interrupts += 1 }
        if let interruptFailure { throw interruptFailure }
    }

    func answer(_ id: AgentRequestID, digest: String?, with answer: ApprovalAnswer) async throws(AgentFailure) {}

    func apply(_ change: SessionSettingsChange) async throws(AgentFailure) {
        state.withLock { $0.applied.append(change) }
        await duringApply?()
        let kind = switch change {
        case .mode: "mode"
        case .model: "model"
        case .effort: "effort"
        case .thinkingTokens: "thinking"
        }
        if let failure = applyFailures[kind] { throw failure }
    }

    func perform(_ command: SessionCommand) async throws(AgentFailure) -> CommandOutput {
        state.withLock { $0.performed.append(command) }
        if let performFailure { throw performFailure }
        guard let output = outputs[command.name] else { throw .unsupported(command.name.rawValue) }
        return output
    }

    func searchFiles(_ query: String) async throws(AgentFailure) -> [FileMatch] {
        state.withLock { $0.searches.append(query) }
        if let searchFailure { throw searchFailure }
        return matches
    }

    func history() async throws(AgentFailure) -> [TimelineItem] { [] }

    func mayHaveReached(after failure: AgentFailure) async -> Bool {
        if case .timedOut = failure { return true }
        return durable && failure == .notRunning
    }

    func stop() async -> AgentExit {
        state.withLock { $0.stops += 1 }
        emit(.exited(Self.stopped))
        return Self.stopped
    }
}

/// Hands out compose agents in launch order; a launch past the last one gets a fresh one.
final class ComposeDrivers: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [ComposeAgent]
    private var given: [ComposeAgent] = []

    init(_ agents: [ComposeAgent] = []) {
        waiting = agents
    }

    var launched: [ComposeAgent] { lock.withLock { given } }
    var last: ComposeAgent? { launched.last }

    var drivers: [AgentKind: ScriptedRuntime.Driver] {
        let next: ScriptedRuntime.Driver = { [self] spec, _ in
            lock.withLock {
                let agent = waiting.isEmpty ? ComposeAgent() : waiting.removeFirst()
                switch spec.conversation {
                case .new(let id): agent.conversation = id
                case .resume(let id): agent.conversation = id
                case .fork: agent.conversation = UUID().uuidString.lowercased()
                }
                agent.mode = spec.mode
                given.append(agent)
                return agent
            }
        }
        return [.claude: next, .codex: next]
    }
}

/// A harness whose agents are compose agents.
func composeHarness(_ agents: [ComposeAgent] = []) async throws -> (EngineHarness, ComposeDrivers) {
    let drivers = ComposeDrivers(agents)
    let h = try await EngineHarness(scripts: [:], drivers: drivers.drivers)
    return (h, drivers)
}

/// Everything an outbox received so far. The outbox is finished: read it once, at the end.
func received(_ outbox: ClientOutbox) async -> [ServerMessage] {
    outbox.finish()
    var collected: [ServerMessage] = []
    for await message in outbox.messages { collected.append(message) }
    return collected
}

extension HostEngine {
    /// What the engine knows became of the message `clientId`.
    func inputState(of clientId: UUID) -> InputState? {
        compose.inputs[clientId]?.state
    }

    /// Repeats of `clientId` waiting, without a connection, for the first send's answer.
    func repeatWaiterCount(_ clientId: UUID) -> Int {
        compose.repeatWaiters[clientId]?.count ?? 0
    }
}

extension HostEngine {
    /// The session `sessionId` was forked from, if it was.
    func forkParent(of sessionId: String) -> String? {
        compose.forkedFrom[sessionId]
    }
}

extension HostEngine {
    /// Gives the session `folders` as if they had been added one by one.
    func plantFolders(_ folders: [String], for sessionId: String) {
        compose.extraDirectories[sessionId] = folders
    }
}

extension HostEngine {
    /// How many clients' searches the engine remembers.
    var searchClientCount: Int { compose.searches.count }
}

extension HostEngine {
    /// Turns Codex fork on, as it will be once Z1 confirms the unload.
    func enableCodexFork() {
        compose.codexForkEnabled = true
    }
}
