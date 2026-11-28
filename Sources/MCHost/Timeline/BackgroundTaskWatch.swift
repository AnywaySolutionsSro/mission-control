import Foundation
import MCProtocol

/// What each Claude session runs in the background, read from its transcript
/// (`ClaudeBackgroundTasks`), apart from the timeline: a session's background work matters
/// whether or not anyone watches its conversation.
///
/// Each `refresh` reads what was appended since the last one, at most `readBudget` bytes,
/// so a long transcript is caught up over several refreshes; until then the answer is
/// `nil` (unknown), never a count from the middle of the file. Reads go through
/// `TranscriptTailer`, with its checks: a regular file of this user under `root`.
public actor BackgroundTaskWatch {
    /// Bytes read per refresh and session.
    public static let defaultReadBudget = 4 * 1_048_576

    private struct Entry {
        var tailer: TranscriptTailer
        var tracker = ClaudeBackgroundTasks()
        var caughtUp = false
    }

    /// `~/.claude/projects`: transcripts are only read from under it.
    nonisolated let root: URL
    private let locate: @Sendable (SessionInfo) -> URL?
    private let readBudget: Int
    private var entries: [String: Entry] = [:]

    /// - Parameter locate: a session's transcript when no hook reported one.
    public init(root: URL, locate: @escaping @Sendable (SessionInfo) -> URL?, readBudget: Int = defaultReadBudget) {
        self.root = root
        self.locate = locate
        self.readBudget = readBudget
    }

    /// Claude Code's transcripts under `home`, found as the timeline finds them.
    public static func claude(home: String) -> BackgroundTaskWatch {
        BackgroundTaskWatch(root: ClaudeTranscriptPath.allowedRoot(home: home)) { session in
            ClaudeTranscriptPath.resolve(cwd: session.projectPath, sessionId: session.id, home: home)
        }
    }

    /// The session's running background tasks after reading what is new; `nil` when there
    /// are none or it cannot tell (no transcript, still catching up, too many).
    /// `reportedPath` is the transcript its hooks reported, used when valid.
    public func refresh(_ session: SessionInfo, reportedPath: String?) -> [BackgroundTaskInfo]? {
        guard var entry = entry(for: session, reportedPath: reportedPath) else { return nil }
        let outcome = entry.tailer.poll { event in
            switch event {
            case .reset: entry.tracker.reset()
            case .line(let line): entry.tracker.consume(line: line)
            }
        }
        entry.caughtUp = outcome == .read(more: false)
        entries[session.id] = entry
        return entry.caughtUp ? entry.tracker.tasks : nil
    }

    /// The session's agent (re)started: nothing it ran before still runs, and what its
    /// transcript already holds is skipped.
    public func restart(_ session: SessionInfo, reportedPath: String?) {
        entries[session.id] = nil
        guard var entry = entry(for: session, reportedPath: reportedPath) else { return }
        _ = entry.tailer.skipToEnd()
        entries[session.id] = entry
    }

    public func forget(_ sessionId: String) {
        entries[sessionId] = nil
    }

    var trackedCount: Int { entries.count }

    /// The session's transcript under `root`: the one its hooks reported when valid, else
    /// where Claude Code writes it. `nil` when neither lies under `root`.
    nonisolated func transcript(of session: SessionInfo, reportedPath: String?) -> URL? {
        let reported = reportedPath.flatMap { ClaudeTranscriptPath.validate($0, root: root) }
        return reported ?? locate(session).flatMap { ClaudeTranscriptPath.validate($0.path, root: root) }
    }

    /// The session's entry, new when its transcript changed; `nil` (and forgotten) when it
    /// has no transcript under `root`.
    private func entry(for session: SessionInfo, reportedPath: String?) -> Entry? {
        guard let transcript = transcript(of: session, reportedPath: reportedPath) else {
            entries[session.id] = nil
            return nil
        }
        if let existing = entries[session.id], existing.tailer.path == transcript.path { return existing }
        return Entry(tailer: TranscriptTailer(path: transcript.path, allowedRoot: root.path, readBudget: readBudget))
    }
}
