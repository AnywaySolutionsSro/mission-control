import Foundation
import MCProtocol

/// One message from the user to a session's agent.
public struct AgentInput: Sendable, Equatable {
    /// The client's id for the message, which `AgentEvent.inputState` names.
    public let clientId: UUID
    public let text: String
    public let mentions: [Mention]
    /// Hold it for the next turn instead of handing it to the running one.
    public let queueForNextTurn: Bool

    public init(clientId: UUID, text: String, mentions: [Mention], queueForNextTurn: Bool) {
        self.clientId = clientId
        self.text = text
        self.mentions = mentions
        self.queueForNextTurn = queueForNextTurn
    }
}

public enum SendReceipt: Sendable, Equatable {
    case startedTurn, injected, queued
}

public enum SessionSettingsChange: Sendable, Equatable {
    case model(String), effort(String), mode(PermissionMode), thinkingTokens(Int?)
}

/// One session's agent, driven through its structured protocol. Both drivers are actors:
/// each owns one `AgentTransport` and knows nothing of the engine, the store or the UI.
public protocol AgentSession: Sendable {
    /// Everything the agent does, in order, ending with `exited`. Read by one consumer.
    nonisolated var events: AsyncStream<AgentEvent> { get }
    /// Spawns the agent and completes its handshake.
    func start() async throws(AgentFailure)
    func send(_ input: AgentInput) async throws(AgentFailure) -> SendReceipt
    /// Takes back a message the agent has not taken yet.
    func cancelInput(_ clientId: UUID) async throws(AgentFailure)
    func interrupt() async throws(AgentFailure)
    /// Answers a request the live process sent, once; any other id is refused. With a
    /// `digest` (`ApprovalRequest.digest`), only the open request that carries it is
    /// answered: one the agent sent later under the same id is refused, and stays open.
    func answer(_ id: AgentRequestID, digest: String?, with answer: ApprovalAnswer) async throws(AgentFailure)
    func apply(_ change: SessionSettingsChange) async throws(AgentFailure)
    func perform(_ command: SessionCommand) async throws(AgentFailure) -> CommandOutput
    func searchFiles(_ query: String) async throws(AgentFailure) -> [FileMatch]
    /// The conversation so far, for one the host did not just drive.
    func history() async throws(AgentFailure) -> [TimelineItem]
    func stop() async -> AgentExit
    /// True when a call that failed with `failure` may still have reached the agent: a write
    /// that timed out, or, under a broker, one whose link or process went away (`notRunning`:
    /// the broker may have journaled the line). A message that failed so is never reported
    /// `dropped`.
    func mayHaveReached(after failure: AgentFailure) async -> Bool
}

extension AgentSession {
    /// Answers the request open under `id`, whichever it is. The engine always names the
    /// request it shows by its digest; this is for callers that hold the driver alone.
    public func answer(_ id: AgentRequestID, with answer: ApprovalAnswer) async throws(AgentFailure) {
        try await self.answer(id, digest: nil, with: answer)
    }

    /// A driver with no broker: only a call that timed out may still have landed.
    public func mayHaveReached(after failure: AgentFailure) async -> Bool {
        if case .timedOut = failure { true } else { false }
    }
}
