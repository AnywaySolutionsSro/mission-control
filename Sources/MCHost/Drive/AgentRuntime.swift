import Foundation

/// How the engine makes transports and drivers: the real ones in the app, scripted ones in tests.
public struct AgentRuntime: Sendable {
    public var makeTransport: @Sendable (TransportSpec) -> any AgentTransport
    /// Nil when no driver exists for the spec's agent.
    public var makeSession: @Sendable (AgentLaunchSpec, _ makeTransport: @escaping @Sendable (TransportSpec) -> any AgentTransport) -> (any AgentSession)?
    public var clock: @Sendable () -> Date

    public init(
        makeTransport: @escaping @Sendable (TransportSpec) -> any AgentTransport,
        makeSession: @escaping @Sendable (
            AgentLaunchSpec, _ makeTransport: @escaping @Sendable (TransportSpec) -> any AgentTransport
        ) -> (any AgentSession)?,
        clock: @escaping @Sendable () -> Date
    ) {
        self.makeTransport = makeTransport
        self.makeSession = makeSession
        self.clock = clock
    }
}
