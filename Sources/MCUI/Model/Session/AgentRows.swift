import Foundation
import MCProtocol

/// One line of the Agents view (⌘⇧A): the session's main agent, a subagent, or a task it
/// runs in the background. Every string is sanitized and bounded when the row is built.
public struct AgentRow: Equatable, Identifiable, Sendable {
    public enum Kind: Equatable, Sendable {
        case main, subagent
        case task(BackgroundTaskInfo.Kind)
    }

    public enum State: Equatable, Sendable {
        case running
        /// The main agent is idle while this many background shells run.
        case waiting(shells: Int)
        /// The main agent waits for the user (an approval or a question).
        case needsYou
        case idle, done, failed, stopped
    }

    /// What Return (or a click) does with the row.
    public enum Opening: Equatable, Sendable {
        /// The conversation's newest row.
        case latest
        /// The subagent's call in the conversation: its strip opens and scrolls into view.
        case capsule(stripId: String, itemId: String)
        /// The task's output, asked of the agent (`SessionCommand.taskOutput`).
        case output(taskId: String)
        case none
    }

    /// What `x` does with the row.
    public enum Stopping: Equatable, Sendable {
        /// `SessionCommand.stopTask`: the driver stops this one task.
        case task(String)
        /// The agent cannot stop it alone: the turn is interrupted, and with it everything
        /// the turn started.
        case interrupt
    }

    /// A stop this client asked for, while it is answered or after it was refused.
    public enum StopNote: Equatable, Sendable {
        case stopping
        case refused(String)
    }

    /// The longest title, in Characters.
    public static let titleLimit = 120
    static let mainId = "main"

    public let id: String
    public let kind: Kind
    public let title: String
    public let state: State
    /// When it started: the host's time, or for a task from an older host when this client
    /// first saw it; nil for the main agent.
    public let startedAt: Date?
    /// How long it ran, or has run until the row was built.
    public let elapsed: TimeInterval?
    /// Calls the subagent made, kept or only counted.
    public let steps: Int?
    /// The tokens it used, as the host last reported; nil when it reported none.
    public let tokens: Int?
    public let opening: Opening
    public let stop: Stopping?
    public let stopNote: StopNote?

    init(
        id: String, kind: Kind, title: String, state: State, startedAt: Date?, elapsed: TimeInterval?, steps: Int?,
        tokens: Int? = nil, opening: Opening, stop: Stopping?, stopNote: StopNote?
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.state = state
        self.startedAt = startedAt
        self.elapsed = elapsed
        self.steps = steps
        self.tokens = TokenCount.valid(tokens)
        self.opening = opening
        self.stop = stop
        self.stopNote = stopNote
    }

    public var isRunning: Bool {
        state == .running
    }

    /// The same row with nothing to stop.
    var withoutStop: AgentRow {
        AgentRow(
            id: id, kind: kind, title: title, state: state, startedAt: startedAt, elapsed: elapsed, steps: steps,
            tokens: tokens, opening: opening, stop: nil, stopNote: stopNote)
    }

    // MARK: Text

    public var kindLabel: String {
        switch kind {
        case .main: "Main agent"
        case .subagent: "Subagent"
        case .task(.shell): "Background shell"
        case .task(.agent): "Background agent"
        case .task(.unknown): "Background task"
        }
    }

    public var stateLabel: String {
        switch state {
        case .running: "Running"
        case .waiting(let shells): shells == 1 ? "Waiting on 1 shell" : "Waiting on \(shells) shells"
        case .needsYou: "Waiting for you"
        case .idle: "Idle"
        case .done: "Done"
        case .failed: "Failed"
        case .stopped: "Stopped"
        }
    }

    /// What `x` would do, for its hint: the task stops alone, or the turn is interrupted.
    public var stopLabel: String? {
        switch stop {
        case .task: "Stop"
        case .interrupt: "Interrupt turn"
        case nil: nil
        }
    }

    public var noteText: String? {
        switch stopNote {
        case .stopping: "Stopping…"
        case .refused(let reason): "Didn't stop: " + reason
        case nil: nil
        }
    }

    /// "850 tokens", "12.3k tokens", "1.2M tokens"; nil when none was reported.
    public var tokensText: String? {
        tokens.map(Self.tokens)
    }

    static func tokens(_ count: Int) -> String {
        // Compared after rounding to one decimal, so 999 950 reads "1.0M", never "1000.0k".
        let thousands = (Double(count) / 100).rounded() / 10
        if count < 1_000 { return count == 1 ? "1 token" : "\(count) tokens" }
        if thousands < 1_000 { return String(format: "%.1fk tokens", thousands) }
        return String(format: "%.1fM tokens", (Double(count) / 100_000).rounded() / 10)
    }

    /// "4 s", "3 min 20 s", "1 h 5 min".
    public static func duration(_ seconds: TimeInterval) -> String {
        let total = seconds.isFinite ? Int(min(max(seconds, 0), 360_000_000)) : 0
        let (hours, minutes, rest) = (total / 3_600, total % 3_600 / 60, total % 60)
        if hours > 0 { return "\(hours) h \(minutes) min" }
        if minutes > 0 { return "\(minutes) min \(rest) s" }
        return "\(rest) s"
    }
}

/// Builds the Agents view's rows from what the client holds: the session, the subagent calls
/// its conversation keeps (`TimelineStore.agentCalls`), and the background tasks it reported
/// (`AgentsViewState`). Nothing is asked of the host.
public enum AgentRows {
    /// What a row is built from, besides the session.
    public struct Sources: Sendable {
        public var calls: [AgentCall] = []
        public var tasks: [AgentTaskRecord] = []
        public var stops: [AgentStopRecord] = []
        public var now: Date
        /// False while the conversation is in a terminal: no row offers a stop.
        public var canStop = true

        public init(
            calls: [AgentCall] = [], tasks: [AgentTaskRecord] = [], stops: [AgentStopRecord] = [], now: Date,
            canStop: Bool = true
        ) {
            self.calls = calls
            self.tasks = tasks
            self.stops = stops
            self.now = now
            self.canStop = canStop
        }
    }

    /// The main agent first, then its subagents, then its background tasks, each oldest first.
    /// A subagent run in the background is one row: its task, matched to the call that
    /// launched it by tool-use id (from a host that names it), with the call's steps; the task
    /// can be stopped alone. Without `canStop` no row has a stop.
    public static func rows(session: SessionInfo, from sources: Sources) -> [AgentRow] {
        let canInterrupt = SessionRowModel(session).canInterrupt
        let shells = sources.tasks.filter { $0.isLive && $0.kind == .shell }.count
        // Only an agent task stands for a subagent; a shell launched by a call is its own row.
        let launched = Set(sources.tasks.filter { $0.kind == .agent }.compactMap(\.toolUseId))
        let launchers = Dictionary(
            sources.calls.filter { launched.contains($0.call.id) }.map { ($0.call.id, $0) }, uniquingKeysWith: { first, _ in first })
        let rows = [main(session, shells: shells, canInterrupt: canInterrupt)]
            + sources.calls.filter { !launched.contains($0.call.id) }.map { subagent($0, now: sources.now, canInterrupt: canInterrupt) }
            + sources.tasks.map { record in
                task(record, agent: session.agent, stops: sources.stops, now: sources.now,
                     launcher: record.toolUseId.flatMap { launchers[$0] })
            }
        return sources.canStop ? rows : rows.map(\.withoutStop)
    }

    static func main(_ session: SessionInfo, shells: Int, canInterrupt: Bool) -> AgentRow {
        let task = CardText.plain(session.task ?? "", maxLength: AgentRow.titleLimit)
        return AgentRow(
            id: AgentRow.mainId, kind: .main, title: task.isEmpty ? SessionRowModel(session).name : task,
            state: mainState(session.status, shells: shells), startedAt: nil, elapsed: nil, steps: nil,
            opening: .latest, stop: canInterrupt ? .interrupt : nil, stopNote: nil)
    }

    static func mainState(_ status: SessionStatus, shells: Int) -> AgentRow.State {
        switch status {
        case .working: .running
        case .waitingOnMe: .needsYou
        case .idle where shells > 0: .waiting(shells: shells)
        case .idle, .unknown: .idle
        case .done: .done
        case .errored: .failed
        case .interrupted: .stopped
        }
    }

    static func subagent(_ agent: AgentCall, now: Date, canInterrupt: Bool) -> AgentRow {
        let call = agent.call
        let state: AgentRow.State = switch call.status {
        case .running: .running
        case .succeeded: .done
        case .failed: .failed
        }
        let elapsed = call.status == .running
            ? now.timeIntervalSince(agent.at) : call.durationMs.map { TimeInterval($0) / 1_000 }
        let title = CardText.plain(call.summary, maxLength: AgentRow.titleLimit)
        return AgentRow(
            id: "call:" + agent.itemId, kind: .subagent, title: title.isEmpty ? call.name : title, state: state,
            startedAt: agent.at, elapsed: elapsed.map { max(0, $0) }, steps: call.stepCount - 1, tokens: call.tokens,
            opening: .capsule(stripId: agent.stripId, itemId: agent.itemId),
            stop: state == .running && canInterrupt ? .interrupt : nil, stopNote: nil)
    }

    /// A background task's row; `launcher` is the subagent call that launched it, whose steps
    /// it shows.
    static func task(
        _ record: AgentTaskRecord, agent: AgentKind, stops: [AgentStopRecord], now: Date, launcher: AgentCall? = nil
    ) -> AgentRow {
        let stop = stops.last { $0.taskId == record.id }
        let state: AgentRow.State = record.isLive ? .running : (stop?.outcome == .stopped ? .stopped : .done)
        let note: AgentRow.StopNote? = switch stop?.outcome {
        case .stopping? where record.isLive: .stopping
        case .refused(let reason)? where record.isLive: .refused(reason)
        default: nil
        }
        return AgentRow(
            id: "task:" + record.id, kind: .task(record.kind), title: record.summary, state: state,
            startedAt: record.startedAt, elapsed: max(0, (record.endedAt ?? now).timeIntervalSince(record.startedAt)),
            steps: launcher.map { $0.call.stepCount - 1 }, tokens: record.tokens,
            // Only Claude reads a task's output back; Codex reports none.
            opening: agent == .claude ? .output(taskId: record.id) : .none,
            stop: record.isLive && note != .stopping ? .task(record.id) : nil, stopNote: note)
    }
}
