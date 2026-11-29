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
    /// When it started: the host's time (`BackgroundTaskInfo.startedAt`), or `firstSeen` from
    /// a host that does not say.
    public let startedAt: Date
    /// The call that launched it, as the host last named it.
    public let toolUseId: String?
    /// Its tokens, as the host last reported.
    public let tokens: Int?

    init(
        id: String, kind: BackgroundTaskInfo.Kind, summary: String, firstSeen: Date, endedAt: Date?,
        startedAt: Date? = nil, toolUseId: String? = nil, tokens: Int? = nil
    ) {
        self.id = id
        self.kind = kind
        self.summary = summary
        self.firstSeen = firstSeen
        self.endedAt = endedAt
        self.startedAt = startedAt ?? firstSeen
        self.toolUseId = toolUseId
        self.tokens = tokens
    }

    /// The record of `task` as first seen at `now`.
    init(listed task: BackgroundTaskInfo, at now: Date) {
        self.init(
            id: task.id, kind: task.kind, summary: CardText.plain(task.summary, maxLength: AgentRow.titleLimit), firstSeen: now,
            endedAt: nil, startedAt: task.startedAt, toolUseId: task.toolUseId, tokens: task.tokens)
    }

    public var isLive: Bool { endedAt == nil }

    func ended(at date: Date?) -> AgentTaskRecord {
        AgentTaskRecord(
            id: id, kind: kind, summary: summary, firstSeen: firstSeen, endedAt: date, startedAt: startedAt,
            toolUseId: toolUseId, tokens: tokens)
    }

    /// Listed again as `task`: running, with what the host says now (what it no longer says
    /// is kept).
    func listed(as task: BackgroundTaskInfo) -> AgentTaskRecord {
        AgentTaskRecord(
            id: id, kind: kind, summary: summary, firstSeen: firstSeen, endedAt: nil, startedAt: task.startedAt ?? startedAt,
            toolUseId: task.toolUseId ?? toolUseId, tokens: task.tokens ?? tokens)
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

/// A `stopTask` this client sent and the host has not answered: one per request, in the
/// order sent. What a list update shows on the row never removes one; only an answer does.
public struct PendingStop: Equatable, Sendable {
    public let taskId: String
    /// Echoed by a host that names its answers (`commandOutput.requestId`).
    public let requestId: UUID
    /// When it was sent: past `AppModel.commandAnswerWindow` it is given up as refused.
    public let sentAt: Date
}

/// The Agents view's state: which session it is open over, the highlighted row, the
/// "Stop all?" question, and per session the background tasks seen and the stops asked for.
/// A value: every change returns the state after it.
public struct AgentsViewState: Equatable, Sendable {
    public struct Open: Equatable, Sendable {
        public let sessionId: String
        /// The highlighted row's id; nil with no row.
        public internal(set) var selectedId: String?
        /// Where the highlighted row was: when it goes, its nearest neighbour is highlighted.
        var selectedIndex = 0
        /// ⌃X ⌃K asked "Stop all?"; Return confirms, Escape keeps everything running.
        public internal(set) var confirmingStopAll = false
        /// Until then `x` and Return are taken and do nothing: a repeated `x` never interrupts
        /// twice, and the Return after "Stop all?" never opens a row.
        var settleUntil: Date?
    }

    /// How long after ⌃X a ⌃K still completes the chord.
    public static let chordWindow: TimeInterval = 1.5
    /// How long `x` and Return rest after an interrupt or "Stop all".
    public static let settleDuration: TimeInterval = 0.6
    /// Task ids longer than this are not sent back to the host.
    static let maxIdBytes = 128

    public internal(set) var open: Open?
    /// When ⌃X was pressed in the view, until ⌃K completes the chord or the view closes.
    var chordStartedAt: Date?
    public private(set) var tasks: [String: [AgentTaskRecord]] = [:]
    public private(set) var stops: [String: [AgentStopRecord]] = [:]
    /// Per session, the stops sent and not yet answered, oldest first.
    public private(set) var pending: [String: [PendingStop]] = [:]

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
        next.pending = pending.filter { ids.contains($0.key) }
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
            if let task = live[record.id] { return record.listed(as: task) }
            return record.isLive ? record.ended(at: now) : record
        }
        let known = Set(records.map(\.id))
        for task in listed where !known.contains(task.id) {
            records.append(AgentTaskRecord(listed: task, at: now))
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

    /// A stop of `taskId` was sent as `requestId`: its row says "Stopping…" and its answer is
    /// awaited. At most `BackgroundTaskInfo.maxTasks` are awaited; past that the oldest is
    /// forgotten.
    func stopping(_ taskId: String, in sessionId: String, requestId: UUID, at sentAt: Date) -> AgentsViewState {
        var next = self.showing(.stopping, for: taskId, in: sessionId)
        let queue = (pending[sessionId] ?? []) + [PendingStop(taskId: taskId, requestId: requestId, sentAt: sentAt)]
        next.pending[sessionId] = Array(queue.suffix(BackgroundTaskInfo.maxTasks))
        return next
    }

    /// A stop of `taskId` is sent and not answered yet.
    func isAwaiting(_ taskId: String, in sessionId: String) -> Bool {
        pending[sessionId]?.contains { $0.taskId == taskId } == true
    }

    /// The host answered a stop of `sessionId`: done (`refusal` nil) or refused. An answer or
    /// error that names its request (`commandOutput.requestId`, `HostErrorSubject.requestId`)
    /// settles that one; an unknown id settles nothing. One that names none (from an older
    /// host) settles the oldest awaited: the host answers a session's commands in order.
    func stopAnswered(in sessionId: String, requestId: UUID?, refusal: String?) -> AgentsViewState {
        guard var queue = pending[sessionId], !queue.isEmpty else { return self }
        let index = requestId.map { id in queue.firstIndex { $0.requestId == id } } ?? 0
        guard let index else { return self }
        let answered = queue.remove(at: index)
        var next = self.showing(refusal.map { .refused($0) } ?? .stopped, for: answered.taskId, in: sessionId)
        next.pending[sessionId] = queue.isEmpty ? nil : queue
        return next
    }

    /// Every stop awaited that was sent before `cutoff` (all, when nil) is given up, refused
    /// with `reason`: an error that names no request (an older host), a dropped link, or no
    /// answer within the window. Its row can be stopped again.
    func stopsFailed(_ reason: String, sentBefore cutoff: Date? = nil) -> AgentsViewState {
        var next = self
        for (sessionId, queue) in pending {
            let (failed, kept) = (
                queue.filter { stop in cutoff.map { stop.sentAt <= $0 } ?? true },
                queue.filter { stop in cutoff.map { stop.sentAt > $0 } ?? false })
            for stop in failed {
                next = next.showing(.refused(reason), for: stop.taskId, in: sessionId)
            }
            next.pending[sessionId] = kept.isEmpty ? nil : kept
        }
        return next
    }

    /// `outcome` is what `taskId`'s row shows, as its newest record.
    private func showing(_ outcome: AgentStopRecord.Outcome, for taskId: String, in sessionId: String) -> AgentsViewState {
        var next = self
        let records = (stops[sessionId] ?? []).filter { $0.taskId != taskId } + [AgentStopRecord(taskId: taskId, outcome: outcome)]
        next.stops[sessionId] = Array(records.suffix(BackgroundTaskInfo.maxTasks))
        return next
    }

    // MARK: Selection

    /// The highlighted row among `rows`: the one selected; when it went, its nearest
    /// neighbour (the row now in its place, or the last); nil with no rows or none selected.
    func selectedIndex(in rows: [AgentRow]) -> Int? {
        guard let open, let id = open.selectedId, !rows.isEmpty else { return nil }
        return rows.firstIndex { $0.id == id } ?? min(open.selectedIndex, rows.count - 1)
    }

    /// The highlight on `rows[index]`.
    func selecting(_ index: Int, in rows: [AgentRow]) -> AgentsViewState {
        guard var open, rows.indices.contains(index) else { return self }
        open.selectedId = rows[index].id
        open.selectedIndex = index
        var next = self
        next.open = open
        return next
    }

    /// The highlight moved by `offset` among `rows`, stopping at both ends.
    func moving(by offset: Int, in rows: [AgentRow]) -> AgentsViewState {
        guard let index = selectedIndex(in: rows) else { return self }
        return selecting(min(max(index + offset, 0), rows.count - 1), in: rows)
    }
}
