import Foundation
import MCProtocol
import Observation

/// A text field that, while focused, takes the keyboard away from the decision keys.
public enum TextInput: Hashable, Sendable {
    case search, reply, newSessionPrompt
}

/// The client's state. Every derived list is computed here when data changes,
/// never in a view's `body` (see `AppModel+Derivation`).
@MainActor
@Observable
public final class AppModel {
    /// Display limits, in Characters, for sanitized text.
    public enum Limits {
        public static let headline = 120
        public static let summary = 160
        public static let detail = 480
        /// The opened well: room for a 16 KiB detail even when every byte becomes a token.
        public static let fullDetail = 131_072
        /// The menu bar's one-line command: longer ones must be opened, not approved inline.
        public static let inlineDetail = 56
        public static let tool = 24
        public static let name = 64
        public static let path = 160
        public static let task = 120
        public static let toast = 160
    }

    public static let decidedLimit = 200
    /// After a card the user had selected is removed by someone else, decision keys
    /// pause this long so a keypress meant for it cannot land on its neighbour.
    public static let settleDuration: TimeInterval = 0.6

    // MARK: Source of truth

    /// Waiting sessions first (longest blocked first), then the most recently active.
    public internal(set) var sessions: [SessionInfo] = []
    /// Pending decisions, oldest first, without those whose verdict is in flight.
    public internal(set) var pending: [DecisionRecord] = []
    /// Resolved decisions, newest first, capped at `decidedLimit`.
    public internal(set) var decided: [DecisionRecord] = []
    public private(set) var connection: ConnectionState = .connecting
    /// Actions taken while the host was unreachable, sent when it is back (see `AppModel+Offline`).
    public internal(set) var queue = OfflineQueue()
    /// While offline: when the state on screen was last live (the cache's save time, or
    /// when the link dropped). Nil while live, or when nothing was ever shown.
    public internal(set) var offlineSince: Date?
    /// The link's last measured round-trip time, nil while unknown or offline.
    public internal(set) var latency: Duration?
    public internal(set) var projects: [ProjectInfo] = []
    /// The Claude subscription's 5-hour and 7-day limits, once the host has heard them.
    public internal(set) var usage: SubscriptionUsage?
    /// Sessions whose agent reported that its sign-in ended (`SessionLifecycleState.needsLogin`).
    public internal(set) var sessionsNeedingLogin: Set<String> = []
    public var selection = InboxSelection() {
        didSet { healthAreaChanged(from: oldValue.area) }
    }
    /// The "Needs you" queue: approvals plus every other kind of attention.
    public let attention = AttentionQueue()
    /// What the Dashboard draws, as the host sent it (see `AppModel+Dashboard`).
    public internal(set) var dashboardData = DashboardData()
    public private(set) var toast: Toast?
    /// The open Review sheet, if any (`AppModel+Review`).
    public internal(set) var review: ReviewModel?
    /// Changed files per session against HEAD, from the latest change list.
    public internal(set) var changeCounts: [String: Int] = [:]
    public private(set) var now: Date

    // MARK: Drafts and modes

    public var query = "" {
        didSet { rebuildFiltered() }
    }
    public internal(set) var searchFocusToken = 0
    /// Bumped when Escape should hand focus from a text field back to the window.
    public internal(set) var blurToken = 0
    public internal(set) var isReplying = false
    public var replyDraft = ""
    public internal(set) var isComposingSession = false
    public var newSessionProjectPath: String?
    public var newSessionPrompt = "" {
        didSet { newSessionError = nil }
    }
    /// The New session panel's current step: the one the keyboard is in.
    public internal(set) var newSessionStep: NewSessionStep = .project
    /// Why the panel did not start the session (shown under the prompt), if it refused.
    public internal(set) var newSessionError: String?
    /// The New session panel's permission mode; choosing one makes it the remembered default.
    public var newSessionPermissionMode: PermissionMode = .rules {
        didSet { sessionDefaults?.save(permissionMode: newSessionPermissionMode) }
    }
    public internal(set) var editingFields: Set<TextInput> = []
    /// Cards whose full detail the user opened (only those may need it to be approved).
    public internal(set) var openedDetails: Set<UUID> = []

    // MARK: Derived

    public internal(set) var cards: [DecisionCardModel] = []
    /// Every pending card, ignoring the search query (the menu bar shows these).
    public internal(set) var pendingCards: [DecisionCardModel] = []
    /// Changes whenever the visible cards' ids change; drives the card animation.
    public internal(set) var cardsVersion = 0
    public internal(set) var sessionRows: [SessionRowModel] = []
    public internal(set) var sessionGroups: [SessionGroup] = []
    public internal(set) var decidedRows: [DecidedRowModel] = []
    public internal(set) var sidebarProjects: [SidebarProject] = []
    public internal(set) var projectChoices: [ProjectChoiceModel] = []

    public var waitingCount: Int { pending.count }
    public var oldestPendingDate: Date? { pending.first?.createdAt }
    public var isEditingText: Bool { !editingFields.isEmpty }
    /// Verdicts are sent while the host is reachable, and queued while it is coming back.
    public var canDecide: Bool { connection == .connected || isQueueing }

    /// True briefly after the selected card was removed by someone else.
    public var isSettling: Bool {
        settleUntil.map { clock() < $0 } ?? false
    }

    /// The selected card, or the first card when the selection is stale.
    public var selectedCard: DecisionCardModel? {
        cards.first { $0.id == selection.decisionId } ?? cards.first
    }

    /// A session this window just asked the host to start, opened as soon as it appears.
    @ObservationIgnored var awaitingStart: (projectPath: String, since: Date)?
    /// How long a started session may take to appear before it's no longer opened for you.
    static let startOpenWindow: TimeInterval = 30

    /// The session whose "End session" is waiting for confirmation, if any.
    public internal(set) var endingSessionId: String?

    public var selectedSession: SessionRowModel? {
        sessionRows.first { $0.id == selection.sessionId }
    }

    /// A session's live terminal is on screen. Plain keys then belong to the terminal, so
    /// the window's shortcut focus steps aside; ⌘-shortcuts (menu commands) still work.
    public var showsLiveTerminal: Bool {
        selection.area == .sessions && selectedSession != nil
    }

    // MARK: Plumbing

    public var onSend: (ClientMessage) -> Void = { _ in }
    /// Asked before an approval is sent (the laptop's app lock); nil sends at once.
    @ObservationIgnored public weak var approvalGate: (any ApprovalGate)?
    /// Approvals waiting for the user to authenticate.
    @ObservationIgnored var authorizing: Set<UUID> = []
    /// The Git panels and the New session worktree choice.
    public let git = GitPanelModel()
    /// Ports: the sessions' dev servers and this Mac's forwards of them (`PortsModel`).
    public let ports: PortsModel
    /// The Artifacts panel (`Views/Artifacts`); sends through `onSend`.
    @ObservationIgnored public private(set) lazy var artifacts = ArtifactsModel { [weak self] in self?.onSend($0) }
    /// Where the New session panel's choices are remembered; nil remembers nothing.
    @ObservationIgnored private(set) var sessionDefaults: SessionDefaults?
    @ObservationIgnored let clock: @Sendable () -> Date
    @ObservationIgnored var settleUntil: Date?
    /// The project name typed so far in the New session panel, and when it was last typed.
    @ObservationIgnored var newSessionTypeahead = ""
    @ObservationIgnored var newSessionTypedAt = Date.distantPast
    /// The project the last session was started in (also kept in `sessionDefaults`).
    @ObservationIgnored var lastProjectPath: String?
    @ObservationIgnored var sanitized: [UUID: SanitizedDecision] = [:]
    @ObservationIgnored var decidedRowCache: [UUID: (record: DecisionRecord, row: DecidedRowModel)] = [:]
    @ObservationIgnored var allSessionRows: [SessionRowModel] = []
    /// Verdicts sent and not yet confirmed by `decisionResolved`. They survive
    /// snapshots, so a reconnect never resurrects a card or sends a different verdict.
    @ObservationIgnored var inFlight: [UUID: InFlightVerdict] = [:]
    /// A snapshot came on the current link, so queued actions can be checked and sent.
    @ObservationIgnored var hasFreshSnapshot = false

    public init(
        now: Date = Date(), clock: @escaping @Sendable () -> Date = { Date() }, ports: PortsModel = PortsModel()
    ) {
        self.now = now
        self.clock = clock
        self.ports = ports
        git.send = { [unowned self] message in self.onSend(message) }
        ports.send = { [weak self] in self?.onSend($0) }
    }

    /// Starts the New session panel from the remembered choices, and remembers new ones.
    public func useSessionDefaults(_ defaults: SessionDefaults) {
        newSessionPermissionMode = defaults.permissionMode
        lastProjectPath = defaults.lastProjectPath
        sessionDefaults = defaults
        git.useDefaults(defaults)
    }

    // MARK: Inputs

    public func apply(_ message: ServerMessage) {
        ports.apply(message)
        switch message {
        case .event(_, let event):
            apply(event)
        case .projects(let list):
            projects = list.sorted { $0.name < $1.name }
            rebuildProjects()
            if isComposingSession, !projects.contains(where: { $0.path == newSessionProjectPath }) {
                preselectProject()
            }
        case .error(let text):
            showToast(.error, CardText.plain(text, maxLength: Limits.toast))
        case .changes, .fileDiff, .fileChunk:
            applyReview(message)
        case .timeline, .pong:
            // Timelines are drawn by the session view (session-view plan); pongs never
            // leave the connection.
            return
        case .ports:
            // Kept by `ports`.
            return
        case .gitActionResult(let result):
            git.apply(message)
            showToast(result.succeeded ? .info : .error, CardText.plain(result.message, maxLength: Limits.toast))
        case .gitInfo, .gitActionPreview:
            git.apply(message)
        case .health(let health):
            dashboardData.health = health
        case .supervisorBudget(let budget):
            dashboardData.budget = budget
        case .forwardAuthorized:
            // Only ever sent to `mc-relay`, which asked for it.
            return
        case .projectState, .ideaUpdated, .threadMessage, .projectSummary, .newSessionDraft:
            // Drawn by the project page (supervisor plan); ignored until then.
            return
        case .sessionLifecycle(let state):
            // The rest of it is drawn by the session lifecycle UI (L2).
            applyLifecycle(state)
        case .agentInventory, .conversations, .loginPrompt, .loginCompleted, .loginFailed, .agentUpdate:
            // Drawn by the session lifecycle UI (L2); ignored until then.
            return
        case .artifacts, .artifactChunk, .artifactPrepared, .artifactError:
            artifacts.apply(message)
        }
    }

    /// Opens a new session the user just started here (the host picks its id, so it is
    /// matched by project within `startOpenWindow`).
    func openIfJustStarted(_ session: SessionInfo) {
        guard let awaiting = awaitingStart, awaiting.projectPath == session.projectPath else { return }
        awaitingStart = nil
        guard clock().timeIntervalSince(awaiting.since) <= Self.startOpenWindow else { return }
        selection.area = .sessions
        selection.sessionId = session.id
    }

    public func apply(_ event: HostEvent) {
        switch event {
        case .snapshot(let newSessions, let newPending, let resolved, _):
            sessions = newSessions
            mergeDecided(resolved)
            inFlight = inFlight.filter { entry in newPending.contains { $0.id == entry.key } }
            retryLostVerdicts(newPending)
            hostSnapshotArrived(sessions: newSessions, pending: newPending)
            pending = newPending.filter { inFlight[$0.id] == nil && !queue.decisionIds.contains($0.id) }
            newSessions.forEach(noteSessionUsage)
            rewatchHealth()
        case .sessionUpdated(let session):
            let isNew = !sessions.contains { $0.id == session.id }
            sessions.removeAll { $0.id == session.id }
            sessions.append(session)
            noteSessionUsage(session)
            if isNew {
                openIfJustStarted(session)
            }
        case .sessionRemoved(let id):
            sessions.removeAll { $0.id == id }
            dashboardData.sessionUsage[id] = nil
            pruneQueue()
        case .decisionCreated(let record):
            pending.removeAll { $0.id == record.id }
            if inFlight[record.id] == nil, !queue.decisionIds.contains(record.id) {
                pending.append(record)
            }
        case .decisionResolved(let record):
            resolve(record)
        case .usage(let latest):
            // Nothing in the inbox or the sessions depends on it; "limit reached" and the
            // dashboard do.
            usage = latest
            applySubscriptionUsage(latest)
            rebuildAttention()
            return
        case .clientConnected(let device):
            showToast(.info, Self.newDeviceMessage(device))
            return
        case .unknown:
            return
        }
        rebuild(userInitiated: false)
        flushQueueIfLive()
    }

    public func apply(_ state: ConnectionState) {
        connection = state
        if state == .connected {
            flushQueueIfLive()
        } else {
            linkLost()
        }
    }

    /// Hides a card the user just decided until the host confirms the verdict.
    func removeOptimistically(_ record: DecisionRecord, verdict: Verdict, message: String?) {
        inFlight[record.id] = InFlightVerdict(verdict: verdict, message: message)
        pending.removeAll { $0.id == record.id }
        rebuild(userInitiated: true)
    }

    private func resolve(_ record: DecisionRecord) {
        pending.removeAll { $0.id == record.id }
        let sent = inFlight.removeValue(forKey: record.id)
        guard record.status != .pending else {
            // Still pending: a queued verdict for it stays queued, its card hidden.
            guard !queue.decisionIds.contains(record.id) else { return }
            pending.append(record)
            return
        }
        dropQueuedVerdict(for: record)
        decided.removeAll { $0.id == record.id }
        decided.insert(record, at: 0)
        decided = Array(decided.prefix(Self.decidedLimit))
        if let sent, !Self.matches(record.status, sent.verdict) {
            showToast(.conflict, Self.conflictMessage(record))
        }
    }

    /// The snapshot's latest resolved decisions plus those already seen, newest first,
    /// so "Decided for you" survives a reconnect. The snapshot's copy of a record wins.
    func mergeDecided(_ resolved: [DecisionRecord]) {
        let ids = Set(resolved.map(\.id))
        let merged = (resolved + decided.filter { !ids.contains($0.id) }).enumerated()
            .sorted { a, b in
                let (dateA, dateB) = (a.element.decidedAt ?? a.element.createdAt, b.element.decidedAt ?? b.element.createdAt)
                return dateA != dateB ? dateA > dateB : a.offset < b.offset
            }
        decided = Array(merged.map(\.element).prefix(Self.decidedLimit))
    }

    /// A snapshot that still lists a decision whose verdict is in flight means the verdict
    /// may have been lost with the old connection. It is re-sent once (deciding is idempotent
    /// on the host); if the next snapshot still lists it, the card comes back with a toast.
    private func retryLostVerdicts(_ newPending: [DecisionRecord]) {
        for record in newPending {
            guard let entry = inFlight[record.id] else { continue }
            if entry.resent {
                inFlight[record.id] = nil
                showToast(.error, Self.lostMessage(record))
            } else {
                inFlight[record.id] = InFlightVerdict(verdict: entry.verdict, message: entry.message, resent: true)
                onSend(.decide(id: record.id, verdict: entry.verdict, message: entry.message))
            }
        }
    }

    static func newDeviceMessage(_ device: ClientDevice) -> String {
        "A new device connected from \(device.address). Review it in Settings › Security on the Studio."
    }

    private static func lostMessage(_ record: DecisionRecord) -> String {
        "“" + CardText.plain(record.headline, maxLength: Limits.headline) + "”: couldn’t send — try again."
    }

    private static func matches(_ status: DecisionStatus, _ verdict: Verdict) -> Bool {
        (status == .allowed && verdict == .allow) || (status == .denied && verdict == .deny)
    }

    static func conflictMessage(_ record: DecisionRecord) -> String {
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
        pruneQueue()
        rebuildAttention()
    }

    /// Advances `now` every `interval` until the task is cancelled.
    public func runClock(interval: Duration = .seconds(1)) async {
        while (try? await Task.sleep(for: interval)) != nil {
            tick()
        }
    }
}

/// A verdict sent to the host and not yet confirmed.
struct InFlightVerdict: Equatable {
    let verdict: Verdict
    let message: String?
    var resent = false
}
