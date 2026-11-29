import Foundation
import MCProtocol

/// A background task a session reported, kept after it ends so the Agents view can say it
/// finished. `firstSeen` is when this client first saw it listed.
public struct AgentTaskRecord: Equatable, Sendable {
    public let id: String
    public let kind: BackgroundTaskInfo.Kind
    /// The command or the agent's description, sanitized and bounded.
    public let summary: String
    public let firstSeen: Date
    /// When the session stopped listing it; nil while it runs.
    public let endedAt: Date?

    public var isLive: Bool { endedAt == nil }

    func ended(at date: Date?) -> AgentTaskRecord {
        AgentTaskRecord(id: id, kind: kind, summary: summary, firstSeen: firstSeen, endedAt: date)
    }
}

/// A stop of one background task this client asked for, and how it ended.
public struct AgentStopRecord: Equatable, Sendable {
    public enum Outcome: Equatable, Sendable {
        case stopping, stopped
        /// The agent or the host said no; the reason is shown on the row, never hidden.
        case refused(String)
    }

    public let taskId: String
    public let outcome: Outcome
}

/// The Agents view's state: which session it is open over, the highlighted row, the
/// "Stop all?" question, and per session the background tasks seen and the stops asked for.
/// A value: every change returns the state after it.
public struct AgentsViewState: Equatable, Sendable {
    public struct Open: Equatable, Sendable {
        public let sessionId: String
        /// The highlighted row's id; nil means the first row.
        public internal(set) var selectedId: String?
        /// ⌃X ⌃K asked "Stop all?"; Return confirms, Escape keeps everything running.
        public internal(set) var confirmingStopAll = false
    }

    /// How long after ⌃X a ⌃K still completes the chord.
    public static let chordWindow: TimeInterval = 1.5
    /// Task ids longer than this are not sent back to the host.
    static let maxIdBytes = 128

    public internal(set) var open: Open?
    /// When ⌃X was pressed in the view, until ⌃K completes the chord or the view closes.
    var chordStartedAt: Date?
    public private(set) var tasks: [String: [AgentTaskRecord]] = [:]
    public private(set) var stops: [String: [AgentStopRecord]] = [:]

    public init() {}

    // MARK: Tasks

    /// Brings the records in step with what `sessions` list now: a new task is recorded at
    /// `now`, one no longer listed ended at `now` (and a stop asked for it succeeded), one
    /// listed again runs again. The records of sessions that are gone are forgotten (an
    /// Agents view open over one closes with the command transients, `reconcileCommands`).
    func noting(_ sessions: [SessionInfo], now: Date) -> AgentsViewState {
        var next = self
        let ids = Set(sessions.map(\.id))
        next.tasks = tasks.filter { ids.contains($0.key) }
        next.stops = stops.filter { ids.contains($0.key) }
        for session in sessions {
            let listed = Self.listed(session.backgroundTasks ?? [])
            guard !listed.isEmpty || next.tasks[session.id] != nil else { continue }
            next.note(listed, in: session.id, now: now)
        }
        return next
    }

    /// The tasks a session lists that can be shown and stopped: an id of 1 to `maxIdBytes`
    /// bytes, each once, at most `BackgroundTaskInfo.maxTasks`.
    static func listed(_ tasks: [BackgroundTaskInfo]) -> [BackgroundTaskInfo] {
        var seen: Set<String> = []
        return tasks.prefix(BackgroundTaskInfo.maxTasks).filter { task in
            (1...maxIdBytes).contains(task.id.utf8.count) && seen.insert(task.id).inserted
        }
    }

    private mutating func note(_ listed: [BackgroundTaskInfo], in sessionId: String, now: Date) {
        let live = Dictionary(uniqueKeysWithValues: listed.map { ($0.id, $0) })
        var records = (tasks[sessionId] ?? []).map { record in
            let isListed = live[record.id] != nil
            guard isListed != record.isLive else { return record }
            return record.ended(at: isListed ? nil : now)
        }
        let known = Set(records.map(\.id))
        for task in listed where !known.contains(task.id) {
            let summary = CardText.plain(task.summary, maxLength: AgentRow.titleLimit)
            records.append(AgentTaskRecord(id: task.id, kind: task.kind, summary: summary, firstSeen: now, endedAt: nil))
        }
        // Past the cap the oldest finished ones go; running ones always stay.
        while records.count > BackgroundTaskInfo.maxTasks, let index = records.firstIndex(where: { !$0.isLive }) {
            records.remove(at: index)
        }
        tasks[sessionId] = records
        let ended = Set(records.filter { !$0.isLive }.map(\.id))
        stops[sessionId] = stops[sessionId]?.map { stop in
            stop.outcome == .stopping && ended.contains(stop.taskId) ? AgentStopRecord(taskId: stop.taskId, outcome: .stopped) : stop
        }
    }

    // MARK: Stops

    /// A stop of `taskId` was sent: it is the newest record for that task.
    func stopping(_ taskId: String, in sessionId: String) -> AgentsViewState {
        var next = self
        var records = (stops[sessionId] ?? []).filter { $0.taskId != taskId }
        records.append(AgentStopRecord(taskId: taskId, outcome: .stopping))
        next.stops[sessionId] = Array(records.suffix(BackgroundTaskInfo.maxTasks))
        return next
    }

    /// The host answered a stop of `sessionId`: the oldest still waiting is stopped, or
    /// refused with `refusal`. The host answers a session's commands in order.
    func stopAnswered(in sessionId: String, refusal: String?) -> AgentsViewState {
        guard let index = stops[sessionId]?.firstIndex(where: { $0.outcome == .stopping }),
              let stop = stops[sessionId]?[index] else { return self }
        var next = self
        next.stops[sessionId]?[index] = AgentStopRecord(taskId: stop.taskId, outcome: refusal.map { .refused($0) } ?? .stopped)
        return next
    }

    /// An error that names no request (an older host): every stop still waiting is refused.
    func stopsFailed(_ reason: String) -> AgentsViewState {
        var next = self
        next.stops = stops.mapValues { records in
            records.map { $0.outcome == .stopping ? AgentStopRecord(taskId: $0.taskId, outcome: .refused(reason)) : $0 }
        }
        return next
    }

    // MARK: Selection

    /// The highlighted row among `rows`: the one selected, or the first.
    func selectedIndex(in rows: [AgentRow]) -> Int? {
        guard !rows.isEmpty else { return nil }
        return open?.selectedId.flatMap { id in rows.firstIndex { $0.id == id } } ?? 0
    }

    /// The highlight moved by `offset` among `rows`, stopping at both ends.
    func moving(by offset: Int, in rows: [AgentRow]) -> AgentsViewState {
        guard var open, let index = selectedIndex(in: rows) else { return self }
        let target = min(max(index + offset, 0), rows.count - 1)
        open.selectedId = rows[target].id
        var next = self
        next.open = open
        return next
    }
}
