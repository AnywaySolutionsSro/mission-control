import Foundation
import MCProtocol

/// A thread's history, read page by page with `thread/turns/list`.
///
/// The rows go through the live mapping (`CodexEventMapper.history`), so a row read here and
/// the same row streamed later are one row. The reading is bounded: at most `maxPages`
/// requests under one deadline for them all, and at most `maxRows` rows, the newest.
enum CodexHistory {
    static let maxPages = 64
    static let maxRows = CodexEventMapper.maxTrackedItems
    static let maxCursorBytes = 1_024
    /// What `timedOut` names when the read as a whole ran out of time.
    static let step = "history"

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
    ///
    /// The whole read has one deadline, `requestTimeout` of awake time, on the session's
    /// `awake` clock and on a `SuspendingClock`: time the Mac sleeps does not count. Past it
    /// the call throws `timedOut("history")`. A page without a list of turns
    /// is refused. When the page limit cuts the read, the rows so far are returned and the
    /// session says so with `notice(.warning("codex-history-cut"))`.
    public func history() async throws(AgentFailure) -> [TimelineItem] {
        try requireRunning()
        let deadline = awake.now().addingTimeInterval(Self.seconds(requestTimeout))
        let realDeadline = SuspendingClock.now + requestTimeout
        var rows: [TimelineItem] = []
        var used: Set<String> = []
        var cursor: String?
        for _ in 0..<CodexHistory.maxPages {
            let left = min(deadline.timeIntervalSince(awake.now()), Self.seconds(realDeadline - SuspendingClock.now))
            guard left > 0 else { throw .timedOut(CodexHistory.step) }
            let page = try await page(after: cursor, within: .seconds(left))
            for turn in try readable(WireField.array(page, "data")) {
                rows += read(turn)
            }
            rows = CodexHistory.newest(rows)
            guard let next = CodexHistory.nextCursor(page, used: used) else { return rows }
            used.insert(next)
            cursor = next
        }
        note("history cut at \(CodexHistory.maxPages) pages")
        publish([.notice(.warning(Self.historyCutWarning))])
        return rows
    }

    /// One page, with what is left of the read's time. A page that is not answered in it
    /// fails the read as a whole.
    private func page(after cursor: String?, within left: Duration) async throws(AgentFailure) -> JSONValue {
        switch await call(.threadTurnsList(id: thread, cursor: cursor), timeout: left) {
        case .result(let value): return value
        case .error(let code, _): throw Self.refusal(code)
        case .failed(.timedOut): throw .timedOut(CodexHistory.step)
        case .failed(let failure): throw failure
        }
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
