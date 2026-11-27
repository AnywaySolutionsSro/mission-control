import Foundation
import MCProtocol
import Observation

/// The client's state. Every derived list is computed here when data changes,
/// never in a view's `body`.
@MainActor
@Observable
public final class AppModel {
    /// Display limits, in Characters, for sanitized text.
    public enum Limits {
        public static let headline = 120
        public static let summary = 160
        public static let detail = 480
        public static let tool = 24
        public static let name = 64
        public static let task = 120
        public static let toast = 160
    }

    public static let decidedLimit = 200

    // MARK: Source of truth

    /// Waiting sessions first (longest blocked first), then the most recently active.
    public private(set) var sessions: [SessionInfo] = []
    /// Pending decisions, oldest first.
    public private(set) var pending: [DecisionRecord] = []
    /// Resolved decisions, newest first, capped at `decidedLimit`.
    public private(set) var decided: [DecisionRecord] = []
    public private(set) var connection: ConnectionState = .connecting
    public private(set) var projects: [ProjectInfo] = []
    public var selection = InboxSelection()
    public private(set) var toast: Toast?
    public private(set) var now: Date

    // MARK: Drafts and modes

    public var query = "" {
        didSet { rebuildFiltered() }
    }
    public internal(set) var searchFocusToken = 0
    public internal(set) var isReplying = false
    public var replyDraft = ""
    public var sessionDraft = ""
    public internal(set) var isComposingSession = false
    public var newSessionProjectPath: String?
    public var newSessionPrompt = ""

    // MARK: Derived

    public private(set) var cards: [DecisionCardModel] = []
    public private(set) var sessionRows: [SessionRowModel] = []
    public private(set) var sessionGroups: [SessionGroup] = []
    public private(set) var decidedRows: [DecidedRowModel] = []
    public private(set) var sidebarProjects: [SidebarProject] = []

    public var waitingCount: Int { pending.count }
    public var oldestPendingDate: Date? { pending.first?.createdAt }

    /// The selected card, or the first card when the selection is stale.
    public var selectedCard: DecisionCardModel? {
        cards.first { $0.id == selection.decisionId } ?? cards.first
    }

    public var selectedSession: SessionRowModel? {
        sessionRows.first { $0.id == selection.sessionId }
    }

    // MARK: Plumbing

    public var onSend: (ClientMessage) -> Void = { _ in }
    @ObservationIgnored private let clock: @Sendable () -> Date
    @ObservationIgnored private var sanitized: [UUID: SanitizedDecision] = [:]
    /// Every pending card, ignoring the search query (the menu bar shows these).
    public private(set) var pendingCards: [DecisionCardModel] = []
    @ObservationIgnored private var allSessionRows: [SessionRowModel] = []
    /// Verdicts sent but not yet confirmed by `decisionResolved`.
    @ObservationIgnored private var optimistic: [UUID: (record: DecisionRecord, verdict: Verdict)] = [:]

    public init(now: Date = Date(), clock: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
        self.clock = clock
    }

    // MARK: Inputs

    public func apply(_ message: ServerMessage) {
        switch message {
        case .event(_, let event):
            apply(event)
        case .projects(let list):
            projects = list.sorted { $0.name < $1.name }
            rebuildSidebar()
        case .error(let text):
            showToast(.error, CardText.plain(text, maxLength: Limits.toast))
        }
    }

    public func apply(_ event: HostEvent) {
        switch event {
        case .snapshot(let newSessions, let newPending):
            sessions = newSessions
            pending = newPending
            optimistic = [:]
        case .sessionUpdated(let session):
            sessions.removeAll { $0.id == session.id }
            sessions.append(session)
        case .sessionRemoved(let id):
            sessions.removeAll { $0.id == id }
        case .decisionCreated(let record):
            pending.removeAll { $0.id == record.id }
            pending.append(record)
        case .decisionResolved(let record):
            resolve(record)
        }
        rebuild()
    }

    public func apply(_ state: ConnectionState) {
        connection = state
    }

    /// Hides a card the user just decided until the host confirms the verdict.
    func removeOptimistically(_ record: DecisionRecord, verdict: Verdict) {
        optimistic[record.id] = (record, verdict)
        pending.removeAll { $0.id == record.id }
        rebuild()
    }

    private func resolve(_ record: DecisionRecord) {
        pending.removeAll { $0.id == record.id }
        let sent = optimistic.removeValue(forKey: record.id)
        guard record.status != .pending else {
            pending.append(record)
            return
        }
        decided.insert(record, at: 0)
        decided = Array(decided.prefix(Self.decidedLimit))
        if let sent, !Self.matches(record.status, sent.verdict) {
            showToast(.conflict, Self.conflictMessage(record))
        }
    }

    private static func matches(_ status: DecisionStatus, _ verdict: Verdict) -> Bool {
        (status == .allowed && verdict == .allow) || (status == .denied && verdict == .deny)
    }

    private static func conflictMessage(_ record: DecisionRecord) -> String {
        let headline = "“" + CardText.plain(record.headline, maxLength: Limits.headline) + "”"
        return record.status == .expired
            ? headline + " had already expired."
            : headline + " was already \(record.status.rawValue) elsewhere."
    }

    // MARK: Toast and clock

    func showToast(_ kind: Toast.Kind, _ message: String) {
        toast = Toast(id: UUID(), kind: kind, message: message)
    }

    public func dismissToast() {
        toast = nil
    }

    /// Clears the toast after `delay` unless the task is cancelled first (a newer
    /// toast replaced this one, or the view went away).
    public func autoDismissToast(after delay: Duration = .seconds(4)) async {
        guard (try? await Task.sleep(for: delay)) != nil else { return }
        toast = nil
    }

    public func tick() {
        now = clock()
    }

    /// Advances `now` every `interval` until the task is cancelled.
    public func runClock(interval: Duration = .seconds(1)) async {
        while (try? await Task.sleep(for: interval)) != nil {
            tick()
        }
    }

    // MARK: Derivation

    private func rebuild() {
        sessions.sort(by: Self.sessionOrder)
        pending.sort { $0.createdAt < $1.createdAt }
        sanitized = pending.reduce(into: [:]) { cache, record in
            cache[record.id] = sanitized[record.id].flatMap { $0.record == record ? $0 : nil }
                ?? SanitizedDecision(record)
        }
        let rows = sessions.map(SessionRowModel.init)
        let rowsById = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        allSessionRows = rows
        pendingCards = pending.compactMap { record in
            sanitized[record.id].map { Self.card($0, session: rowsById[record.sessionId]) }
        }
        decidedRows = decided.map(DecidedRowModel.init)
        if let id = selection.sessionId, rowsById[id] == nil {
            selection.sessionId = nil
        }
        rebuildFiltered()
        rebuildSidebar()
    }

    private func rebuildFiltered() {
        let needle = query.trimmingCharacters(in: .whitespaces).lowercased()
        let previous = cards.map(\.id)
        cards = needle.isEmpty ? pendingCards : pendingCards.filter { $0.searchKey.contains(needle) }
        sessionRows = needle.isEmpty
            ? allSessionRows
            : allSessionRows.filter { ($0.name + " " + $0.projectName + " " + $0.task).lowercased().contains(needle) }
        sessionGroups = Dictionary(grouping: sessionRows, by: \.projectPath)
            .map { SessionGroup(id: $0.key, name: $0.value[0].projectName, sessions: $0.value) }
            .sorted { $0.name < $1.name }
        clampSelection(previous: previous)
    }

    private func rebuildSidebar() {
        let waiting = Set(sessions.filter { $0.status == .waitingOnMe }.map(\.projectPath))
        let source = projects.isEmpty
            ? Array(Set(sessions.map(\.projectPath))).map { (CardText.projectName($0), $0) }
            : projects.map { (CardText.plain($0.name, maxLength: Limits.name), $0.path) }
        sidebarProjects = source
            .map { SidebarProject(id: $0.1, name: $0.0, isWaiting: waiting.contains($0.1)) }
            .sorted { $0.name < $1.name }
    }

    /// Keeps the selected card valid: if it vanished, select the card now at its index.
    private func clampSelection(previous: [UUID]) {
        guard let id = selection.decisionId, !cards.contains(where: { $0.id == id }) else { return }
        guard let oldIndex = previous.firstIndex(of: id), !cards.isEmpty else {
            selection.decisionId = nil
            return
        }
        selection.decisionId = cards[min(oldIndex, cards.count - 1)].id
    }

    private static func card(_ s: SanitizedDecision, session: SessionRowModel?) -> DecisionCardModel {
        let project = session?.projectName ?? "unknown"
        let name = session?.name ?? CardText.plain(s.record.sessionId, maxLength: Limits.name)
        return DecisionCardModel(
            id: s.record.id,
            sessionId: s.record.sessionId,
            headline: s.headline,
            summary: s.summary,
            toolLabel: s.toolLabel,
            detail: s.detail,
            showsPrompt: s.record.toolName == "Bash",
            projectName: project,
            sessionName: name,
            createdAt: s.record.createdAt,
            searchKey: [s.headline, s.summary, s.detail.text, project, name].joined(separator: " ").lowercased()
        )
    }

    private static func sessionOrder(_ a: SessionInfo, _ b: SessionInfo) -> Bool {
        let aWaiting = a.status == .waitingOnMe
        let bWaiting = b.status == .waitingOnMe
        if aWaiting != bWaiting { return aWaiting }
        if a.lastActivity != b.lastActivity {
            return aWaiting ? a.lastActivity < b.lastActivity : a.lastActivity > b.lastActivity
        }
        return a.id < b.id
    }
}
