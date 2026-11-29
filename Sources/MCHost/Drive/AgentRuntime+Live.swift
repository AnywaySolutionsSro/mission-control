import Foundation
import MCProtocol

extension AgentRuntime {
    /// The wall clock: it moves, which is all a driver's deadlines need.
    static let wallClock: @Sendable () -> Date = { Date() }

    /// The app's runtime: each agent runs as a real process (`SubprocessTransport`), driven
    /// by its own driver. Events are dated by the wall clock; request deadlines run on the
    /// awake clock (`SleepSafeClock.system`), so the Studio's sleep times out no request.
    ///
    /// A launch spec with an unsafe value makes no session (`nil`): the reason goes to the
    /// log, as a code and never as the value.
    public static func live(log: @escaping @Sendable (String) -> Void) -> AgentRuntime {
        AgentRuntime(
            makeTransport: { SubprocessTransport($0) },
            makeSession: { spec, makeTransport in
                switch spec.agent {
                case .claude:
                    do throws(AgentFailure) {
                        return try ClaudeSession.make(
                            spec: spec, makeTransport: makeTransport, clock: wallClock, awake: .system, log: log)
                    } catch {
                        log("host: session \(spec.sessionId) has an unsafe launch value (\(error.logWord))")
                        return nil
                    }
                case .codex:
                    return CodexSession.make(
                        spec: spec, makeTransport: makeTransport, clock: wallClock, awake: .system, log: log)
                case .unknown:
                    return nil
                }
            },
            clock: wallClock)
    }

    /// Runs nothing: no agent has a driver. What an engine gets when none was given, so
    /// that nothing built without a runtime can ever start a real agent.
    public static let unavailable = AgentRuntime(
        makeTransport: { _ in NoTransport() }, makeSession: { _, _ in nil }, clock: wallClock)
}

/// The transport of `AgentRuntime.unavailable`: it never runs a process.
struct NoTransport: AgentTransport {
    static let exit = AgentExit(status: nil, signal: nil, reason: .crashed, stderrTail: "")

    func start() throws(TransportFailure) -> AsyncStream<TransportEvent> { throw .notRunning }
    func write(_ line: Data) async throws(TransportFailure) { throw .notRunning }
    func closeInput() async {}
    func stop(grace: Duration) async -> AgentExit { Self.exit }
    func identity() async -> ProcessIdentity? { nil }
}
