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
