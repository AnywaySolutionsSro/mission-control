import Foundation
import MCProtocol

/// The control requests Octopod sent to `claude` and has no answer to yet, by request id.
///
/// A request is opened before its line is written, so an answer that arrives while the write
/// is still in flight is kept for the caller. Every request has a deadline: `expire` fails
/// the ones that passed it. At most `maxPending` are open at once.
struct ControlCorrelator {
    typealias Reply = Result<JSONValue, AgentFailure>
    typealias Waiter = CheckedContinuation<Reply, Never>

    static let maxPending = 64
    static let idPrefix = "octopod_"
    /// The highest number `reserve` moves the counter to: a journal's numbers end there.
    static let maxReserved: UInt64 = 1 << 53

    private struct Pending {
        /// The request's subtype, for `timedOut` and the log: never its content.
        let name: String
        var deadline: Date
        var waiter: Waiter?
        /// An answer that came before the caller waited.
        var reply: Reply?
    }

    private var counter: UInt64 = 0
    private var pending: [String: Pending] = [:]

    var isEmpty: Bool { pending.isEmpty }
    var count: Int { pending.count }
    /// Requests whose caller is waiting (for tests).
    var waiters: Int { pending.values.count { $0.waiter != nil } }

    /// A request id no earlier request of this session had.
    mutating func next() -> String {
        counter &+= 1
        return Self.idPrefix + String(counter)
    }

    /// An earlier driver of the same process used `id` (it is in the journal): `next()` does
    /// not return it again. An id that is not of `next()`'s shape changes nothing.
    mutating func reserve(_ id: String) {
        guard id.hasPrefix(Self.idPrefix), let number = UInt64(id.dropFirst(Self.idPrefix.count)) else { return }
        reserve(through: number)
    }

    /// `next()` returns no id numbered `number` or below, up to `maxReserved`.
    mutating func reserve(through number: UInt64) {
        counter = max(counter, min(number, Self.maxReserved))
    }

    /// Opens request `id`. False when `maxPending` are open already: nothing is kept.
    mutating func open(_ id: String, name: String, deadline: Date) -> Bool {
        guard pending.count < Self.maxPending else { return false }
        pending[id] = Pending(name: name, deadline: deadline)
        return true
    }

    /// Moves the deadline of an open request: for one whose line took long to be written.
    mutating func extend(_ id: String, to deadline: Date) {
        pending[id]?.deadline = deadline
    }

    /// Waits for the answer to an open request. It resumes at once when the answer is
    /// already here, and with `notRunning` for an id that is not open.
    mutating func `await`(_ id: String, _ waiter: Waiter) {
        guard let entry = pending[id] else {
            waiter.resume(returning: .failure(.notRunning))
            return
        }
        if let reply = entry.reply {
            pending[id] = nil
            waiter.resume(returning: reply)
        } else {
            pending[id]?.waiter = waiter
        }
    }

    /// Hands `reply` to whoever waits for `id`. False when `id` is not open or was answered
    /// before: the first answer stands.
    @discardableResult
    mutating func resolve(_ id: String, _ reply: Reply) -> Bool {
        guard let entry = pending[id], entry.reply == nil else { return false }
        if let waiter = entry.waiter {
            pending[id] = nil
            waiter.resume(returning: reply)
        } else {
            pending[id]?.reply = reply
        }
        return true
    }

    /// Forgets a request whose line was never written.
    mutating func discard(_ id: String) {
        pending[id] = nil
    }

    /// Fails every unanswered request whose deadline is at or before `now` with
    /// `timedOut(<its name>)`. Returns how many.
    @discardableResult
    mutating func expire(at now: Date) -> Int {
        let late = pending.filter { $0.value.reply == nil && $0.value.deadline <= now }
        for (id, entry) in late {
            resolve(id, .failure(.timedOut(entry.name)))
        }
        return late.count
    }

    /// Fails every unanswered request: the process is gone, or the session was stopped.
    mutating func failAll(_ failure: AgentFailure) {
        for id in pending.keys {
            resolve(id, .failure(failure))
        }
    }
}
