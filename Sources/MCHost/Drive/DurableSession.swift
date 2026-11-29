import Foundation

/// A session whose agent may run under a broker and outlive the host. The engine reaches
/// these through the protocol, whatever the driver. Over a transport that is not a broker's
/// they do what the comments say for "no broker".
public protocol DurableSession: AgentSession {
    /// Ends the session and leaves its agent running under its broker: the events end
    /// without `exited`, and a later host attaches and restores. With no broker, `stop()`.
    func detach() async
    /// Cuts the journal at the last place the session was at rest. The host calls it after
    /// it stored the events it took. False when nothing was cut: nothing new, events the
    /// consumer has not taken, or no broker.
    func checkpoint() async -> Bool
    /// Why the agent's broker was never reached or was lost; nil while all is well and with
    /// no broker. After the events ended without `exited`, the host reads this, scans, and
    /// reaps the agent by identity before it starts anything for the session.
    func brokerFailure() async -> BrokerFailure?
    /// The agent's requests that wait for an answer, oldest first.
    var openRequests: [AgentRequestID] { get async }
    /// The agent's requests that have their answer, oldest first, the most recent ones:
    /// answered by this session, or by an earlier host according to the journal. A host that
    /// restored a session resolves its own records with these.
    var answeredRequests: [AgentRequestID] { get async }
}
