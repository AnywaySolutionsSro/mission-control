import Foundation

/// Which sessions' events are a replay: what a restored driver re-tells from its broker's
/// journal (spec §6a.2). Owned by `HostEngine`; a value type, so every change is the engine's own.
///
/// While a session is gated its events rebuild the timeline and the session's state and
/// re-bind its approvals to their stored decisions, and cause nothing else: no push, no
/// notification, no new decision and no answer. A restore queues all of its events before
/// `start()` returns; the engine then knows how many the driver had emitted
/// (`EventCounting`) and lets the gate end with the last of them. Events the driver emitted
/// live in that moment are counted with the replay: the gate errs towards quiet, never
/// towards a second push or a second answer.
struct ReplayGate {
    /// Gated sessions, by how many of their events are still a replay. Nil: no count yet,
    /// every event is a replay.
    private var remaining: [String: Int?] = [:]

    /// The session's events are a replay from now on, until `expect` or `end` says otherwise.
    mutating func begin(_ sessionId: String) {
        remaining[sessionId] = .some(nil)
    }

    /// The next `events` events of a gated session are its replay. True when there are
    /// none: the gate ended here, and the caller settles the restore now.
    mutating func expect(_ sessionId: String, events: Int) -> Bool {
        guard remaining[sessionId] != nil else { return false }
        guard events > 0 else {
            remaining[sessionId] = nil
            return true
        }
        remaining[sessionId] = .some(events)
        return false
    }

    /// One event of the session was handled. True when it was the last of its replay: the
    /// gate ended with it, and the caller settles the restore now.
    mutating func handled(_ sessionId: String) -> Bool {
        guard case .some(.some(let left)) = remaining[sessionId] else { return false }
        guard left > 1 else {
            remaining[sessionId] = nil
            return true
        }
        remaining[sessionId] = .some(left - 1)
        return false
    }

    /// The session's events are live again (or it is gone).
    mutating func end(_ sessionId: String) {
        remaining[sessionId] = nil
    }

    /// True while the session's events are a replay.
    func suppressesSideEffects(_ sessionId: String) -> Bool {
        remaining[sessionId] != nil
    }

    var isEmpty: Bool { remaining.isEmpty }
}

/// A driver that counts the events it emitted, from its first on. After a restore the
/// count is how many events its replay queued (and any it emitted live since).
protocol EventCounting: AgentSession {
    var emittedEvents: Int { get async }
}

extension ClaudeSession: EventCounting {
    var emittedEvents: Int { emitted }
}

extension CodexSession: EventCounting {
    var emittedEvents: Int { emitted }
}
