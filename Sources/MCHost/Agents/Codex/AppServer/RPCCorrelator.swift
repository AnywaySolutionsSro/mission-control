import Foundation
import MCProtocol

/// The JSON-RPC requests Octopod sent to app-server and has no answer to yet, by request id.
///
/// A request is opened before its line is written, so an answer that arrives while the write
/// is still in flight is kept for the caller. Every request has a deadline: `expire` fails
/// the ones that passed it. Deadlines are instants of the session's awake clock
/// (`SleepSafeClock`), so the time the Mac sleeps passes no deadline. At most `maxPending` are open at once, so a process that answers
/// nothing cannot make the table grow.
struct RPCCorrelator {
    /// How a request ended. An error's message is app-server's text: untrusted, never logged.
    enum Reply: Sendable, Equatable {
        case result(JSONValue), error(code: Int, message: String), failed(AgentFailure)
    }

    typealias Waiter = CheckedContinuation<Reply, Never>

    static let maxPending = 64

    private struct Pending {
        /// The request's method, for `timedOut` and the log: never its params.
        let name: String
        var deadline: Date
        var waiter: Waiter?
        /// An answer that came before the caller waited.
        var reply: Reply?
    }

    private var counter: Int64 = 0
    private var pending: [Int64: Pending] = [:]

    var isEmpty: Bool { pending.isEmpty }
    var count: Int { pending.count }

    /// A request id no earlier request of this session had: 1, 2, 3, …
    mutating func next() -> Int64 {
        counter &+= 1
        return counter
    }

    /// The highest id `reserve` moves the counter to: a journal's numbers end there (2^53).
    static let maxReserved: Int64 = 1 << 53

    /// Ids up to `id` are taken (an earlier host of the same process used them, or may
    /// have): `next()` returns none of them. The counter only moves forward.
    mutating func reserve(through id: Int64) {
        counter = max(counter, min(id, Self.maxReserved))
    }

    /// Opens request `id`. False when `maxPending` are open already: nothing is kept.
    mutating func open(_ id: Int64, name: String, deadline: Date) -> Bool {
        guard pending.count < Self.maxPending else { return false }
        pending[id] = Pending(name: name, deadline: deadline)
        return true
    }

    /// Moves the deadline of an open request: for one whose line took its time to be written.
    mutating func setDeadline(_ id: Int64, _ deadline: Date) {
        pending[id]?.deadline = deadline
    }

    /// Waits for the answer to an open request. It resumes at once when the answer is
    /// already here, and with `notRunning` for an id that is not open.
    mutating func `await`(_ id: Int64, _ waiter: Waiter) {
        guard let entry = pending[id] else {
            waiter.resume(returning: .failed(.notRunning))
            return
        }
        if let reply = entry.reply {
            pending[id] = nil
            waiter.resume(returning: reply)
        } else {
            pending[id]?.waiter = waiter
        }
    }

    /// Hands `reply` to whoever waits for `id`, and returns the request's method. `nil` when
    /// `id` is not open or was answered before: the first answer stands.
    @discardableResult
    mutating func resolve(_ id: Int64, _ reply: Reply) -> String? {
        guard let entry = pending[id], entry.reply == nil else { return nil }
        if let waiter = entry.waiter {
            pending[id] = nil
            waiter.resume(returning: reply)
        } else {
            pending[id]?.reply = reply
        }
        return entry.name
    }

    /// Forgets a request whose line was never written.
    mutating func discard(_ id: Int64) {
        pending[id] = nil
    }

    /// Fails every unanswered request whose deadline is at or before `now` with
    /// `timedOut(<its method>)`. Returns how many.
    @discardableResult
    mutating func expire(at now: Date) -> Int {
        let late = pending.filter { $0.value.reply == nil && $0.value.deadline <= now }
        for (id, entry) in late {
            resolve(id, .failed(.timedOut(entry.name)))
        }
        return late.count
    }

    /// Fails every unanswered request: the process is gone, or the session was stopped.
    mutating func failAll(_ failure: AgentFailure) {
        for id in pending.keys {
            resolve(id, .failed(failure))
        }
    }
}
