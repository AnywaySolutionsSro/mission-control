import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// A harness whose agents are stub drivers, handed out in launch order.
func stubHarness(
    _ stubs: [StubAgent], log: @escaping @Sendable (String) -> Void = { _ in }
) async throws -> EngineHarness {
    try await EngineHarness(scripts: [:], drivers: StubDrivers(stubs).drivers, log: log)
}

extension EngineHarness {
    /// Starts a session in `demo` and returns its id.
    @discardableResult
    func start(prompt: String? = nil, agent: AgentKind = .claude, mode: PermissionMode = .rules) async throws -> String {
        let before = Set(await sessions().map(\.id))
        let reply = await engine.handle(.startSession(projectPath: project, prompt: prompt, permissionMode: mode, agent: agent))
        #expect(reply.count == 1 && reply.allSatisfy { if case .sessionStarted = $0 { true } else { false } }, "\(reply)")
        return try #require(await sessions().first { !before.contains($0.id) }?.id)
    }

    func pendingDecision(for sessionId: String) throws -> DecisionRecord {
        let record = DecisionRecord(
            id: UUID(), sessionId: sessionId, requestId: UUID().uuidString, toolName: "Bash", headline: "Run a command",
            detail: "ls", status: .pending, decidedBy: nil, reason: nil, createdAt: clock.now, decidedAt: nil)
        try store.insert(record)
        return record
    }

    func decision(_ id: UUID) throws -> DecisionRecord? {
        try store.decision(id: id)
    }
}

/// Collects log lines.
final class DriveLog: Sendable {
    private let lines = Mutex<[String]>([])
    var all: [String] { lines.withLock { $0 } }
    var sink: @Sendable (String) -> Void { { line in self.lines.withLock { $0.append(line) } } }
    func contains(_ part: String) -> Bool { all.contains { $0.contains(part) } }
}

func readyEvent(_ conversation: String, mode: PermissionMode = .rules, version: String? = "2.1.332") -> AgentEvent {
    .ready(AgentReady(conversationId: conversation, model: "opus", mode: mode, cliVersion: version, subscription: "max"))
}

let crashExit = AgentExit(status: nil, signal: 9, reason: .crashed, stderrTail: "warming up\n\u{1B}[31mfatal\u{1B}[0m: out of memory\n")
let endedExit = AgentExit(status: 0, signal: nil, reason: .endOfStream, stderrTail: "")

/// A transport that only names its process.
struct NamedProcess: AgentTransport {
    let process: ProcessIdentity

    func start() throws(TransportFailure) -> AsyncStream<TransportEvent> { throw .notRunning }
    func write(_ line: Data) async throws(TransportFailure) {}
    func closeInput() async {}
    func stop(grace: Duration) async -> AgentExit { endedExit }
    func identity() async -> ProcessIdentity? { process }
}

/// A durable transport whose broker is gone.
struct LostBroker: DurableTransport {
    let gaps = AsyncStream<ClosedRange<Int64>> { $0.finish() }
    let degradation = AsyncStream<BrokerDegradation?> { $0.finish() }

    func start() throws(TransportFailure) -> AsyncStream<TransportEvent> { throw .notRunning }
    func write(_ line: Data) async throws(TransportFailure) {}
    func write(_ line: Data, id: UUID) async throws(TransportFailure) {}
    func closeInput() async {}
    func stop(grace: Duration) async -> AgentExit { AgentExit(status: nil, signal: nil, reason: .crashed, stderrTail: "") }
    func identity() async -> ProcessIdentity? { nil }
    func replay() async -> TransportReplay? { nil }
    func position() async -> Int64 { 0 }
    func failure() async -> BrokerFailure? { .gone }
    func pin(through seq: Int64) async {}
    func checkpoint(through seq: Int64) async {}
    func detach() async {}
}
