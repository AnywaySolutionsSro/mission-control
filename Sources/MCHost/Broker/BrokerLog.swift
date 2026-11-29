import os

/// What a broker writes to the system log (`log show --predicate 'subsystem == "app.octopod.agentd"'`).
///
/// A broker has no terminal and nobody collects its exit status, so this is where a failure
/// can be found. An entry holds a fixed event name, the session's id and one number (a status
/// or an `errno`). It never holds a line of the agent or the host, the environment, an
/// argument or a path: `note` takes nothing a caller could put one into.
struct BrokerLog: Sendable {
    /// The events a broker logs.
    enum Event: String, Sendable {
        case started, agentStarted, agentNotStarted, metaNotWritten, journalRefused, journalGivenUp, exitNotJournaled
        case hostAttached, hostDetached, hostRefused, hostTooFarBehind, stopRequested, ended, notStarted, linesLost
    }

    private static let logger = Logger(subsystem: "app.octopod.agentd", category: "broker")

    /// The session's id when it is a UUID, and `-` for anything else: nothing else is logged as text.
    let session: String

    init(sessionId: String) {
        session = BrokerPaths.isSessionId(sessionId) ? sessionId : "-"
    }

    func note(_ event: Event, _ number: Int32 = 0) {
        Self.logger.notice("\(event.rawValue, privacy: .public) session=\(session, privacy: .public) n=\(number, privacy: .public)")
    }

    /// The `errno` of a failed journal call, and 0 for a failure that has none.
    static func errno(_ failure: JournalFailure) -> Int32 {
        guard case .io(let code) = failure else { return 0 }
        return code
    }
}
