import Foundation
import MCProtocol
import Synchronization

/// The brain on the Anthropic API key: today's `SupervisorAgent`, unchanged, behind the seam.
/// Every request still passes `gate` (the run's reservation in the ledger) before it is sent
/// and is settled after. The key itself is read by the agent from its `APIKeyProvider`, for
/// each run, and goes nowhere but the request's `x-api-key` header.
///
/// It remembers the latest turn of each thread, which is the one `cancel` stops: the service
/// runs one turn per thread at a time.
struct APIBrain: SupervisorBrain {
    let agent: SupervisorAgent
    let gate: SupervisorSpendGate
    private let turns = Turns()

    init(agent: SupervisorAgent, gate: SupervisorSpendGate) {
        self.agent = agent
        self.gate = gate
    }

    /// Runs the agent once. Its answer becomes `.proposal` (if it proposed), `.ideas` (an
    /// ideas turn), then `.finished` with what the turn's requests were charged; an error
    /// becomes one `.failed`. No text deltas or activity: the agent does not stream. A turn
    /// nobody reads any more is cancelled.
    func turn(_ input: BrainTurn) -> AsyncStream<BrainEvent> {
        AsyncStream { continuation in
            let task = Task {
                let charged = Mutex(0.0)
                let metered = SupervisorSpendGate(reserve: gate.reserve) { reserved, cost, usage in
                    charged.withLock { $0 += cost }
                    await gate.settle(reserved, cost, usage)
                }
                let result = await agent.run(SupervisorTask(input), gate: metered)
                for event in Self.events(result, usage: .dollars(charged.withLock { $0 })) {
                    continuation.yield(event)
                }
                continuation.finish()
            }
            turns.set(task, for: input.thread)
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Cancels the thread's turn. A request in flight is cut; the agent settles it as possibly
    /// billed and the turn ends with `.failed`.
    func cancel(thread: ThreadKey) async {
        turns.cancel(thread)
    }

    /// The events of one agent result, in order.
    static func events(_ result: Result<SupervisorAnswer, SupervisorAgentError>, usage: BrainUsage) -> [BrainEvent] {
        switch result {
        case .failure(let error):
            [.failed(BrainFailure(error))]
        case .success(.ideas(let value)):
            [.ideas(value), .finished(text: "", usage: usage)]
        case .success(.text(let text, let action)):
            (action.map { [.proposal($0)] } ?? []) + [.finished(text: text, usage: usage)]
        }
    }

    /// The latest turn of each thread, so it can be cancelled.
    private final class Turns: Sendable {
        private let tasks = Mutex<[ThreadKey: Task<Void, Never>]>([:])

        func set(_ task: Task<Void, Never>, for thread: ThreadKey) {
            tasks.withLock { $0[thread] = task }
        }

        func cancel(_ thread: ThreadKey) {
            tasks.withLock { $0[thread] }?.cancel()
        }
    }
}

extension BrainFailure {
    /// What an error of the API agent means at the seam.
    init(_ error: SupervisorAgentError) {
        switch error {
        case .missingAPIKey: self = .missingKey
        case .refused(let reason): self = .budget(reason)
        case .runCap: self = .runCap
        case .api(let failure): self = .api(failure)
        case .noAnswer(let reason): self = .noAnswer(reason)
        }
    }
}
