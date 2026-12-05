import Foundation

/// One pane of the server, as `list-panes -a` reports it (`TmuxController.panes`). Everything
/// here is tmux's answer and untrusted: a line that does not have this shape is skipped.
public struct TmuxPane: Equatable, Sendable {
    /// The pane's session, a name `TmuxController.validate` accepts.
    public let session: String
    /// The session's id, `$` and digits (`TmuxController.isSessionId`): tmux never gives it
    /// to another session while the server runs, so a kill by it never hits a newer one.
    public let sessionId: String
    /// The pane's process: the program the pane was started with, or what it exec'd into.
    public let pid: Int32
    /// The pane's process has exited and tmux keeps the pane (`remain-on-exit`).
    public let dead: Bool
    /// The folder the pane's process is in, as tmux reads it; may be empty.
    public let path: String
    /// The command the pane was started (or last respawned) with, as tmux prints it.
    public let command: String

    /// What `list-panes` prints per pane. The command is last: it is the field most likely
    /// to hold a tab, and a line is split at its first five tabs only.
    static let format = "#{session_name}\t#{session_id}\t#{pane_pid}\t#{pane_dead}\t#{pane_current_path}\t#{pane_start_command}"
    /// At most this many panes are read; the rest of the listing is not looked at.
    static let maxPanes = 256
    /// A longer line is read up to this many bytes only: its first five fields come first,
    /// and the start of its command, which names the agent and the conversation, is kept. An
    /// old engine's TUI whose start prompt made its line longer is still listed (Z3 M-6).
    static let maxLineBytes = 16_384

    /// The panes in `listing`, at most `maxPanes`, in tmux's order.
    static func parse(_ listing: String) -> [TmuxPane] {
        var panes: [TmuxPane] = []
        for line in listing.split(separator: "\n", omittingEmptySubsequences: true) {
            guard panes.count < maxPanes else { break }
            if let pane = pane(String(line)) { panes.append(pane) }
        }
        return panes
    }

    private static func pane(_ whole: String) -> TmuxPane? {
        // A cut inside a character leaves a replacement character at the command's end.
        let line = whole.utf8.count <= maxLineBytes ? whole : String(decoding: whole.utf8.prefix(maxLineBytes), as: UTF8.self)
        let fields = line.split(separator: "\t", maxSplits: 5, omittingEmptySubsequences: false).map(String.init)
        guard fields.count == 6, (try? TmuxController.validate(name: fields[0])) != nil, TmuxController.isSessionId(fields[1]),
              let pid = Int32(fields[2]), pid > 1, fields[3] == "0" || fields[3] == "1"
        else { return nil }
        return TmuxPane(
            session: fields[0], sessionId: fields[1], pid: pid, dead: fields[3] == "1", path: fields[4], command: fields[5])
    }
}
