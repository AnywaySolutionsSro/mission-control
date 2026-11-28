import Foundation

// INTEGRATION STUB (H3): H2's TimelineService defines the real
// `HostEngine.transcriptMoved(sessionId:path:)`. Delete this file when merging H2 and keep
// H3's call in `sessionStarted` (HostEngine+Lifecycle.swift).
extension HostEngine {
    /// The session's transcript is now `path` (validated: a `.jsonl` under ~/.claude/projects).
    func transcriptMoved(sessionId: String, path: String) {
        log("host: session \(sessionId) transcript is \(URL(fileURLWithPath: path).lastPathComponent)")
    }
}
