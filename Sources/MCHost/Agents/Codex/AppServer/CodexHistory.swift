import Foundation
import MCProtocol

/// A thread's history, read page by page with `thread/turns/list`.
///
/// The rows go through the live mapping (`CodexEventMapper.history`), so a row read here and
/// the same row streamed later are one row. The reading is bounded: at most `maxPages`
/// requests, each with the session's deadline, and at most `maxRows` rows, the newest.
enum CodexHistory {
    static let maxPages = 64
    static let maxRows = CodexEventMapper.maxTrackedItems
    static let maxCursorBytes = 1_024

    /// The cursor of the page after `page`, or `nil` when there is none: Codex names none,
    /// what it names is not a bounded string, or it was already used (a loop).
    static func nextCursor(_ page: JSONValue, used: Set<String>) -> String? {
        guard let cursor = WireField.string(page, "nextCursor"), (1...maxCursorBytes).contains(cursor.utf8.count),
              !used.contains(cursor)
        else { return nil }
        return cursor
    }

    /// The last `maxRows` of `rows`.
    static func newest(_ rows: [TimelineItem]) -> [TimelineItem] {
        rows.count > maxRows ? Array(rows.suffix(maxRows)) : rows
    }
}

extension CodexSession {
    /// The conversation so far, oldest first. The turn that runs now is left out: its rows
    /// are streamed, and reading them as history would close them. The session also learns
    /// which turn each row belongs to, for a fork or a rewind at that row.
    public func history() async throws(AgentFailure) -> [TimelineItem] {
        try requireRunning()
        var rows: [TimelineItem] = []
        var used: Set<String> = []
        var cursor: String?
        for _ in 0..<CodexHistory.maxPages {
            let page = try await request(.threadTurnsList(id: thread, cursor: cursor))
            for turn in WireField.array(page, "data") ?? [] {
                rows += read(turn)
            }
            rows = CodexHistory.newest(rows)
            guard let next = CodexHistory.nextCursor(page, used: used) else { return rows }
            used.insert(next)
            cursor = next
        }
        note("history cut at \(CodexHistory.maxPages) pages")
        return rows
    }

    /// One turn of a history page as rows.
    private func read(_ turn: JSONValue) -> [TimelineItem] {
        let id = WireField.id(turn, "id").flatMap { CodexEventMapper.isItemId($0) ? $0 : nil }
        guard id == nil || id != currentTurnId else { return [] }
        let rows = mapper.history([turn], at: clock())
        if let id {
            for row in rows { turnOf.set(row.id, id) }
        }
        return rows
    }
}
