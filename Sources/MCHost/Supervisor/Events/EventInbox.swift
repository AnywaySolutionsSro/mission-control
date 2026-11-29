import Foundation
import MCProtocol

/// Something the host saw happen to work the Supervisor proposed or follows (assistant spec
/// §6.3). Only host-made facts: ids, states and, in the inbox, times. Never text from a
/// session, an agent or a model, so an event can carry no instruction.
enum SupervisorEvent: Codable, Sendable, Hashable {
    /// What became of a proposal record.
    enum Outcome: String, Codable, Sendable {
        case accepted, dismissed, stale

        /// The outcome a record settled in `state` has; none for `open`.
        init?(_ state: SupervisorProposal.State) {
            switch state {
            case .open: return nil
            case .done: self = .accepted
            case .dismissed: self = .dismissed
            case .stale: self = .stale
            }
        }
    }

    /// What a session linked to a plan step did.
    enum SessionChange: String, Codable, Sendable {
        case finishedTurn, ended, errored, waitingOnYou

        /// The change a session that now has `status` made; none for a status that is not one
        /// (working, interrupted, unknown).
        init?(_ status: SessionStatus) {
            switch status {
            case .idle: self = .finishedTurn
            case .done: self = .ended
            case .errored: self = .errored
            case .waitingOnMe: self = .waitingOnYou
            case .working, .interrupted, .unknown: return nil
            }
        }
    }

    case proposal(id: UUID, outcome: Outcome)
    case session(id: String, step: UUID?, change: SessionChange)
    case step(id: UUID, status: DerivedStatus)

    /// Events with the same key are the same fact: a newer one replaces the older.
    var key: String {
        switch self {
        case .proposal(let id, _): "proposal:\(id.uuidString)"
        case .session(let id, _, let change): "session:\(id):\(change.rawValue)"
        case .step(let id, _): "step:\(id.uuidString)"
        }
    }

    /// Whether the event may wake the Supervisor for a goal it follows: a session that
    /// stopped or waits, or a step whose work finished, failed or needs the user. A proposal's
    /// outcome, a step that started or was proposed, only waits for the next turn.
    var wakes: Bool {
        switch self {
        case .proposal: false
        case .session: true
        case .step(_, let status): [.needsYou, .finished, .failed].contains(status)
        }
    }
}

/// The events each thread has not been told yet (assistant spec §6.3). The next turn of the
/// thread, typed or a wake, takes them all (`drain`) and they are gone. Held in memory only:
/// a restart forgets them, and the board's own state is still there to read.
struct EventInbox: Sendable {
    /// Events kept per thread; past it the oldest are dropped.
    static let maxPerThread = 50
    /// Threads kept; past it the thread whose newest event is oldest is dropped.
    static let maxThreads = 64

    struct Entry: Sendable, Hashable {
        let event: SupervisorEvent
        let at: Date
    }

    private(set) var threads: [ThreadKey: [Entry]] = [:]

    /// Adds `event` to `thread`. One with the same key that is pending is replaced (it moves
    /// to the end, with the new time), so a repeated fact is told once.
    mutating func add(_ event: SupervisorEvent, thread: ThreadKey, at: Date) {
        var entries = threads[thread] ?? []
        entries.removeAll { $0.event.key == event.key }
        entries.append(Entry(event: event, at: at))
        threads[thread] = Array(entries.suffix(Self.maxPerThread))
        guard threads.count > Self.maxThreads, let oldest = threads.min(by: { Self.newest($0.value) < Self.newest($1.value) })
        else { return }
        threads[oldest.key] = nil
    }

    /// When the newest of `entries` happened.
    private static func newest(_ entries: [Entry]) -> Date {
        entries.reduce(.distantPast) { max($0, $1.at) }
    }

    /// The thread's pending events, oldest first; the thread has none after.
    mutating func drain(_ thread: ThreadKey) -> [Entry] {
        threads.removeValue(forKey: thread) ?? []
    }

    /// How many events `thread` holds.
    func count(_ thread: ThreadKey) -> Int {
        threads[thread]?.count ?? 0
    }
}
