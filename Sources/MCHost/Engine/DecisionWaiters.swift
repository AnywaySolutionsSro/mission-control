import Foundation
import MCProtocol

/// The hook connections waiting on each pending decision, and the grace timers of
/// decisions whose hooks have all gone. Owned and serialised by `HostEngine`.
struct DecisionWaiters {
    typealias Waiter = CheckedContinuation<HookReply, Never>

    private var waiters: [UUID: [UUID: Waiter]] = [:]
    private var graceTimers: [UUID: (generation: Int, task: Task<Void, Never>)] = [:]
    private var nextGeneration = 0
    /// Claude's tool input of each pending question, from the hook that last attached: an
    /// answer is sent back inside it (`QuestionPrompt.updatedInput`).
    private var inputs: [UUID: JSONValue] = [:]

    func count(for decision: UUID) -> Int {
        waiters[decision]?.count ?? 0
    }

    /// Registers a waiter and stops any grace timer: the hook is back.
    mutating func add(_ waiter: Waiter, token: UUID, for decision: UUID) {
        waiters[decision, default: [:]][token] = waiter
        cancelGrace(for: decision)
    }

    /// Removes one waiter, if it is still registered.
    mutating func remove(token: UUID, for decision: UUID) -> Waiter? {
        let waiter = waiters[decision]?.removeValue(forKey: token)
        if waiters[decision]?.isEmpty == true {
            waiters[decision] = nil
        }
        return waiter
    }

    /// Remembers (or with nil, keeps) the tool input a question is answered inside.
    mutating func note(input: JSONValue?, for decision: UUID) {
        guard let input else { return }
        inputs[decision] = input
    }

    func input(for decision: UUID) -> JSONValue? {
        inputs[decision]
    }

    /// Removes and returns every waiter of a decision, and stops its grace timer.
    mutating func removeAll(for decision: UUID) -> [Waiter] {
        cancelGrace(for: decision)
        inputs[decision] = nil
        return Array(waiters.removeValue(forKey: decision)?.values ?? [:].values)
    }

    /// Starts a grace timer whose `fire` receives its generation, replacing any earlier one.
    mutating func startGrace(for decision: UUID, make: (Int) -> Task<Void, Never>) {
        cancelGrace(for: decision)
        nextGeneration += 1
        graceTimers[decision] = (nextGeneration, make(nextGeneration))
    }

    /// True (and the timer forgotten) when `generation` is the decision's current grace timer.
    mutating func takeGrace(for decision: UUID, generation: Int) -> Bool {
        guard graceTimers[decision]?.generation == generation else { return false }
        graceTimers[decision] = nil
        inputs[decision] = nil
        return true
    }

    private mutating func cancelGrace(for decision: UUID) {
        graceTimers.removeValue(forKey: decision)?.task.cancel()
    }
}
