import Foundation

/// How the engine makes transports and drivers: the real ones in the app, scripted ones in tests.
public struct AgentRuntime: Sendable {
    public var makeTransport: @Sendable (TransportSpec) -> any AgentTransport
    /// Nil when no driver exists for the spec's agent.
    public var makeSession: @Sendable (AgentLaunchSpec, _ makeTransport: @escaping @Sendable (TransportSpec) -> any AgentTransport) -> (any AgentSession)?
    /// The time drivers measure request deadlines on. It must move: a clock that stands
    /// still never expires a request. A driver's writes and its stop are bounded in real
    /// time as well, whatever this clock does.
    public var clock: @Sendable () -> Date
    /// Where agents run when they outlive the host: under a broker each (spec §6a). Nil
    /// runs each agent as a process of the host's own (`makeTransport`).
    public var broker: BrokerRuntime?

    public init(
        makeTransport: @escaping @Sendable (TransportSpec) -> any AgentTransport,
        makeSession: @escaping @Sendable (
            AgentLaunchSpec, _ makeTransport: @escaping @Sendable (TransportSpec) -> any AgentTransport
        ) -> (any AgentSession)?,
        clock: @escaping @Sendable () -> Date, broker: BrokerRuntime? = nil
    ) {
        self.broker = broker
        self.makeTransport = makeTransport
        self.makeSession = makeSession
        self.clock = clock
    }
}
