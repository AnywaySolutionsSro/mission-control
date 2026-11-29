import Foundation

/// What a session's broker is told about app-server's lines, and when its journal may be
/// pinned and cut (spec §6a.2). The broker itself never parses a line.
extension CodexLaunch {
    /// A line of app-server that starts with one of these is a streamed piece: the
    /// `item/completed` that follows repeats what it carried (a message's text, a command's
    /// output, a plan). The broker keeps such lines in a ring of their own and drops them
    /// first. app-server writes a notification's `method` before its `params`, so the
    /// prefix is the start of the line. The reasoning prefix covers every `item/reasoning/…`
    /// notification; none of them is read by the mapper.
    static let ephemeralPrefixes: [Data] = [
        #"{"method":"item/agentMessage/delta""#, #"{"method":"item/commandExecution/outputDelta""#,
        #"{"method":"item/plan/delta""#, #"{"method":"item/reasoning/"#,
    ].map { Data($0.utf8) }

    /// True when the journal may be cut after `event`: a turn ended, however it ended, and no
    /// request of app-server's is open. `openApprovals` is how many are; any number but 0 is
    /// "some are". A restore from what is kept then begins at a session that is idle.
    static func isCheckpoint(_ event: AgentEvent, openApprovals: Int) -> Bool {
        guard case .turnEnded = event else { return false }
        return openApprovals == 0
    }

    /// True for the last event of a start: `catalog`. The handshake to pin runs up to it,
    /// not up to `ready`: the four reads that follow the thread's load are answered after
    /// `ready`, and a restore builds the catalog from those answers.
    static func endsHandshake(_ event: AgentEvent) -> Bool {
        guard case .catalog = event else { return false }
        return true
    }
}
