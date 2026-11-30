import Foundation
import MCProtocol
import Synchronization

/// The brain on the Anthropic API key: today's `SupervisorAgent`, unchanged, behind the seam.
/// Every request still passes the turn's gate (the run's reservation in the ledger) before it
/// is sent and is settled after. The key itself is read by the agent from its
/// `APIKeyProvider`, for each run, and goes nowhere but the request's `x-api-key` header.
///
/// One `APIBrain` serves the service for its life. It remembers the turn in flight of each
/// thread, which is the one `cancel` stops; the service runs one turn per thread at a time.
struct APIBrain: SupervisorBrain {
    let agent: SupervisorAgent
    private let turns = Turns()

    init(agent: SupervisorAgent) {
        self.agent = agent
    }

    /// Runs the agent once. Its answer becomes `.proposal` (if it proposed), `.ideas` (an
    /// ideas turn), then `.finished` with what the turn's requests were charged; an error
    /// becomes one `.failed`. A turn that `streams` first reports, as they happen, each
    /// request (`.restart`), its text (`.textDelta`) and its tool calls (`.activity`). The last
    /// event is sent after the agent returned, so after every request was settled. A turn
    /// nobody reads any more is cancelled; its request is still settled, by the agent.
    func turn(_ input: BrainTurn) -> AsyncStream<BrainEvent> {
        AsyncStream { continuation in
            let id = UUID()
            let task = turns.start(id, for: input.thread) {
                let charged = Mutex(0.0)
                let metered = SupervisorSpendGate(reserve: input.gate.reserve) { reserved, cost, usage in
                    charged.withLock { $0 += cost }
                    await input.gate.settle(reserved, cost, usage)
                }
                let progress = input.streams ? Self.reporter(continuation) : nil
                let result = await agent.run(SupervisorTask(input), gate: metered, progress: progress)
                turns.finish(id, for: input.thread)
                for event in Self.events(result, usage: .dollars(charged.withLock { $0 })) {
                    continuation.yield(event)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Cancels the thread's turn in flight. A request in flight is cut; the agent settles it
    /// as possibly billed and the turn then ends with `.failed`.
    func cancel(thread: ThreadKey) async {
        turns.cancel(thread)
    }

    /// Threads with a turn in flight.
    var threadsInFlight: Set<ThreadKey> { turns.threads }

    /// What reports the agent's progress as events on `continuation`.
    static func reporter(_ continuation: AsyncStream<BrainEvent>.Continuation) -> @Sendable (SupervisorAgent.Progress) -> Void {
        { progress in continuation.yield(event(progress)) }
    }

    /// The event of one step of the agent's progress.
    static func event(_ progress: SupervisorAgent.Progress) -> BrainEvent {
        switch progress {
        case .request: .restart
        case .text(let text): .textDelta(text)
        case .tool(let name, let state): .activity(toolName: name, state: state)
        }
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

    /// The turn in flight of each thread, so it can be cancelled. A turn is entered before
    /// its task can end and leaves when its agent returns, unless a newer turn took its place.
    private final class Turns: Sendable {
        private let tasks = Mutex<[ThreadKey: (id: UUID, task: Task<Void, Never>)]>([:])

        func start(_ id: UUID, for thread: ThreadKey, _ body: @escaping @Sendable () async -> Void) -> Task<Void, Never> {
            tasks.withLock { tasks in
                let task = Task { await body() }
                tasks[thread] = (id, task)
                return task
            }
        }

        func finish(_ id: UUID, for thread: ThreadKey) {
            tasks.withLock { tasks in
                if tasks[thread]?.id == id { tasks[thread] = nil }
            }
        }

        func cancel(_ thread: ThreadKey) {
            tasks.withLock { $0[thread]?.task }?.cancel()
        }

        var threads: Set<ThreadKey> { tasks.withLock { Set($0.keys) } }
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
