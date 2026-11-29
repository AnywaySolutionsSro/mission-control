import Foundation

/// What a session's broker is told about Claude's lines, and when its journal may be cut
/// (spec §6a.2). The broker itself never parses a line.
extension ClaudeLaunch {
    /// A line of the process that starts with one of these is a streamed piece
    /// (`stream_event`): the complete `assistant` line that follows repeats its text. The
    /// broker keeps such lines in a ring of their own and drops them first.
    static let ephemeralPrefixes: [Data] = [Data(#"{"type":"stream_event""#.utf8)]

    /// True when the journal may be cut after `event`: a turn ended, however it ended, and no
    /// request of the CLI's is open. `openApprovals` is how many are; any number but 0 is
    /// "some are". A restore from what is kept then begins at a session that is idle.
    static func isCheckpoint(_ event: AgentEvent, openApprovals: Int) -> Bool {
        guard case .turnEnded = event else { return false }
        return openApprovals == 0
    }
}

extension ClaudeSession {
    /// True when the journal may be cut at this moment: a restore from what is kept would
    /// then begin at a session at rest. The host asks this when an event passed
    /// `ClaudeLaunch.isCheckpoint`, and sends the broker no `checkpoint` while it is false:
    /// - a turn runs, or a request is open;
    /// - the CLI holds a message it has not started on, or a message was written whose turn
    ///   has not begun: a restore must still know that message's id to show it;
    /// - a message was written that the process has not named yet (for two turns at most);
    /// - a refusal is owed or still being written: its request is in the journal, its
    ///   answer not yet.
    var mayCheckpoint: Bool {
        phase == .running && !mapper.turnIsRunning && mapper.openApprovals.isEmpty && !mapper.hasQueuedInputs
            && !awaitingTurn && unacked.isEmpty && owed.isEmpty && !isRefusing
    }
}
