import Foundation
import MCProtocol
import Observation

/// A text field that, while focused, takes the keyboard away from the decision keys.
public enum TextInput: Hashable, Sendable {
    case search, reply, newSessionPrompt, threadMessage
    /// A question card's "Other…" field.
    case questionOther
    /// A field of a form card (an MCP server's elicitation).
    case formField
    /// Settings › Projects: the path of a source to add.
    case projectSourcePath
    /// The open session's name in its header (W4-NAME), New session's Name step, and the
    /// name a supervisor proposal starts its session with.
    case sessionName, newSessionName, startName
    /// The command palette's field (⌘K) and a command's argument sheet.
    case palette, commandArgument
    /// The project page's "Add a note" field.
    case noteText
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
        public static let modelName = 32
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
    /// Verdicts given while the host was unreachable, sent when it is back (see `AppModel+Offline`).
    public internal(set) var queue = OfflineQueue()
    /// Messages sent while the host was unreachable, sent in order when it is back (spec R26).
    public internal(set) var heldSends = HeldSends()
    /// "Reconnecting…", once the link has been down for `LinkMemory.chipDelay`.
    public internal(set) var reconnectChip: ReconnectChip?
    /// The link's drop, catch-up and what the Studio promises about repeated messages.
    @ObservationIgnored var link = LinkMemory()
    /// While offline: when the state on screen was last live (the cache's save time, or
    /// when the link dropped). Nil while live, or when nothing was ever shown.
    public internal(set) var offlineSince: Date?
    /// The link's last measured round-trip time, nil while unknown or offline.
    public internal(set) var latency: Duration?
    public internal(set) var projects: [ProjectInfo] = []
    /// The host has listed its projects at least once (an empty list is then really empty).
    public internal(set) var hasProjectList = false
    /// The Claude subscription's 5-hour and 7-day limits, once the host has heard them.
    public internal(set) var usage: SubscriptionUsage?
    /// Every change may open or leave a project page, change the watched timeline and
    /// start or stop the Dashboard's health watch (see `projectSelectionChanged`,
    /// `syncWatch` and `healthAreaChanged`).
    public var selection = InboxSelection() {
        didSet {
            if selection.projectPath != oldValue.projectPath {
                projectSelectionChanged(from: oldValue.projectPath)
            }
            selectionChanged(from: oldValue)
            reviewReplyFollowsSelection()
            syncWatch()
            healthAreaChanged(from: oldValue.area)
            supervisorDockChanged()
            reconcileFocus()
        }
    }
    /// Where the keyboard is, and the shortcut overlay (`AppModel+Focus`).
    public internal(set) var focusState = KeyboardFocus()
    /// Focus bookkeeping no view draws.
    @ObservationIgnored var focusClock = FocusClock()
    /// The open project page's supervisor state (see `AppModel+ProjectPage`).
    public internal(set) var projectPage: ProjectPageStore?
    /// The supervisor's latest budget (its spend this billing period), once the host
    /// reports it. Settings shows it, and every project page starts from it.
    public internal(set) var supervisorBudget: SupervisorBudget?
    /// Supervisor messages whose session control the user clicked in this run, until (and
    /// after) the host records them as sent: each sends once (see `AppModel+SupervisorControl`).
    public internal(set) var controlledProposals: Set<UUID> = []
    /// The "Needs you" queue: approvals plus every other kind of attention.
    public let attention = AttentionQueue()
    /// What the Dashboard draws, as the host sent it (see `AppModel+Dashboard`).
    public internal(set) var dashboardData = DashboardData()
    /// The supervisor panel available in every area (see `AppModel+SupervisorPanel`).
    public let supervisorPanel = SupervisorPanelStore()
    /// The Supervisor's replies being written (`threadDelta`, `threadActivity`).
    public let threadStreams = ThreadStreams()
    /// AI leftovers on the Studio's disk (see `AppModel+Housekeeping`).
    public let housekeeping = HousekeepingStore()
    /// Agents that run on the Studio without Octopod, and the Ends sent for them
    /// (`AppModel+Lingering`).
    public internal(set) var lingering = LingeringStore()
    /// The Studio's project sources and Settings' add flow (`AppModel+ProjectSources`).
    public let projectSources = ProjectSourcesModel()
    /// The projects' logos, fetched once per hash (see `AppModel+Logos`).
    public let logos = ProjectLogos()
    /// The supervisor's suggestions feed (see `AppModel+Suggestions`).
    public let suggestions = SuggestionsStore()
    /// The goals board (A6), shown on a project page.
    public let board = GoalBoardStore()
    /// The assistant's proposal records and the state of their cards (A6).
    public let assistantCards = AssistantCardStore()
    /// The Supervisor page (⌘4): its tab, the memory view, a "next step" waiting for the board.
    public let supervisorPage = SupervisorPageStore()
    /// A goal's title being typed on the board.
    public internal(set) var boardEditor: GoalEditor?
    public internal(set) var toast: Toast? {
        didSet { commitHeldActionIfGone() }
    }
    /// The action an Undo toast holds back, and when it is sent (`AppModel+Undo`).
    @ObservationIgnored var heldAction: HeldAction?
    @ObservationIgnored var undoDeadline: Task<Void, Never>?
    @ObservationIgnored var undoLifetime = AppModel.defaultUndoLifetime
    @ObservationIgnored var undoMaxLife = AppModel.defaultUndoMaxLife
    /// Whether some text field has the keyboard, wherever it is (`AppModel+Undo`).
    @ObservationIgnored var textFieldHasKeyboard: @MainActor () -> Bool = AppModel.keyWindowEditsText
    /// The open Review sheet, if any (`AppModel+Review`).
    public internal(set) var review: ReviewModel?
    /// Changed files per session against HEAD, from the latest change list.
    public internal(set) var changeCounts: [String: Int] = [:]
    public private(set) var now: Date

    // MARK: Session view

    /// Conversations of recently watched sessions, at most `timelineCacheSize`.
    public internal(set) var timelines: [String: TimelineStore] = [:]
    /// "Interrupt and open in a terminal?" waiting for its yes (`AppModel+Handoff`).
    public internal(set) var terminalAsk: TerminalAsk?
    /// Opens and returns sent and not yet seen in the session's drive, by session id.
    public internal(set) var terminalFlights: [String: HandoffFlight] = [:]
    /// Input a host refused with `presenceRequired` because it would wake a wide-mode session
    /// (`AppModel+Wake`), held by session while the wake is signed.
    var wakes: [String: [ClientMessage]] = [:]
    /// Recent commands (by request id) and control claims (by message id), so one refused
    /// for a wake can be sent again.
    var wakeResends: [UUID: (sessionId: String, message: ClientMessage)] = [:]
    /// The sessions in a terminal at the last host event: a session leaving it is noticed.
    @ObservationIgnored var terminalSessions: Set<String> = []
    /// The open panel and each panel's last content (`AppModel+Handoff`).
    public internal(set) var panels = SessionPanels()
    /// A rewind of files or of the conversation while its dry run or its yes is awaited
    /// (`AppModel+Rewind`).
    public internal(set) var rewind: RewindRequest?
    /// The dry run each session was sent and has not answered, and when (`AppModel+Rewind`):
    /// settled only by its preview, a dropped link, or `owedDryRunWindow`.
    var owedDryRuns: [String: Date] = [:]
    /// The request id each owed dry run went with: a host that echoes it is matched by it.
    var dryRunRequests: [String: UUID] = [:]
    /// The sessions list beside the open session: shown by default, hidden only by its
    /// button, and shown again whenever the user leaves the area (`selectionChanged`).
    public internal(set) var isSessionListShown = true
    /// The composer has the keyboard: the window's shortcut focus steps aside, as for the
    /// live terminal. Set by the composer itself, and by `focusComposer()`.
    public internal(set) var isComposerFocused = false {
        didSet {
            // Typing in the composer withdraws a card's request for the keyboard.
            if isComposerFocused { cardFocusRequest = nil }
            // The composer lost the keyboard: its `@` picker goes.
            if !isComposerFocused { closeMentionPicker() }
            if isComposerFocused != oldValue { reconcileFocus() }
        }
    }
    /// The conversation's turn cursor (`j`/`k`): a user or assistant row, or a tool strip,
    /// of the shown session.
    public internal(set) var turnCursorId: String?
    /// Settings: tool strips show as one quiet line each, or every call (the shell keeps it
    /// in step with `AppSettings.toolSteps`).
    public var toolSteps: ToolStepsChoice = .collapsed
    /// Each session's draft: text, caret and selection, mentions (`AppModel+Drafts`). Not
    /// observed as a whole: each session's draft is observed on its own, so typing invalidates
    /// only the composer that shows it.
    @ObservationIgnored var draftStore = DraftStore()
    /// Each session's sent prompts for ↑ / ↓ (`AppModel+Drafts`).
    @ObservationIgnored var promptHistories: [String: PromptHistory] = [:]
    /// Messages sent to a session that its conversation does not show yet (`AppModel+Compose`).
    public internal(set) var sentInputs = SentInputs()
    /// What each structured session offers: commands, models, modes (`AppModel+Modes`).
    public internal(set) var catalogs = SessionCatalogStore()
    /// Mode switches sent and not yet confirmed by the session's update; the chip shows them.
    public internal(set) var modeChanges: [String: ModeChange] = [:]
    /// Narrower modes chosen while a turn ran: the running turn keeps the wider one, and the
    /// chosen mode applies from the next turn (`AppModel+Modes`).
    public internal(set) var nextTurnModes: [String: PermissionMode] = [:]
    /// The session whose switch to "Allow everything" waits for the user's yes, if any.
    public internal(set) var pendingBypassConfirmation: String?
    /// The host has answered a sent message with `inputState` on this link: it confirms
    /// messages and takes a repeated `clientId` once, so "Send again" may reuse an id.
    public internal(set) var hostConfirmsInputs = false
    /// The command palette, while open (`AppModel+Commands`).
    public internal(set) var palette: PaletteState?
    /// A palette row's argument sheet, while open.
    public internal(set) var commandArgument: CommandArgumentRequest?
    /// The latest command answer per session, until dismissed (`CommandOutputView`).
    public internal(set) var commandOutputs: [String: ShownCommandOutput] = [:]
    /// The Agents view (⌘⇧A) and the background tasks and stops it remembers (`AppModel+AgentsView`).
    public internal(set) var agentsView = AgentsViewState()
    /// Raised when the model fills the composer: its caret goes to the end, or to
    /// `composerCaret` when that names the text it fills in.
    public internal(set) var composerCaretRequest = 0
    public internal(set) var composerCaret: ComposerCaret?
    /// The `@` picker over the shown session's composer, while a mention is typed (`AppModel+Mentions`).
    public internal(set) var mentionPicker: MentionPicker?
    /// The caret the picker's `@word` was read at (UTF-16).
    @ObservationIgnored var mentionCaret: Int?
    /// Per session, the draft Escape closed the picker on: it stays closed until the draft changes.
    @ObservationIgnored var mentionDismissedText: [String: String] = [:]
    /// What the host announced in its latest snapshot (`apply(hostFeatures:)`).
    public internal(set) var hostFeatures: Set<HostFeature> = []
    /// The file search waiting out `mentionDebounce`.
    @ObservationIgnored var mentionSearch: Task<Void, Never>?
    /// How the debounce waits (tests wait on their own clock).
    @ObservationIgnored var mentionSleep: SidebarLayout.Sleep = { try await Task.sleep(for: $0) }
    /// Each session's palette rows, built once per catalog (`AppModel+Commands`).
    public internal(set) var paletteIndexes: [String: PaletteIndex] = [:]
    /// The click-catcher behind the palette or the argument sheet.
    public internal(set) var commandBackdrop: CommandBackdrop?
    @ObservationIgnored var commandBackdropGeneration = 0
    @ObservationIgnored var commandOutputSequence = 0
    /// The row of a removed session whose ended conversation is still shown.
    public internal(set) var endedSessions: [String: SessionRowModel] = [:]
    /// The session whose timeline the host is streaming to us, if any.
    @ObservationIgnored var watchedSessionId: String?
    /// `timelines` keys, least recently watched first.
    @ObservationIgnored var timelineOrder: [String] = []
    /// The per-frame gate for timeline items and the idle sessions' clocks (`AppModel+Timeline`).
    @ObservationIgnored let timelineFlow = TimelineFlow()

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
    /// The agent the New session panel starts (its step shows only with two usable agents).
    public internal(set) var newSessionAgent: AgentKind = .claude
    /// The panel starts a new conversation or resumes a saved one.
    public internal(set) var newSessionMode: NewSessionMode = .start
    /// The collapsed "Options" row (model, effort) is open.
    public internal(set) var isNewSessionOptionsOpen = false
    /// The model and effort chosen under Options; nil keeps the default.
    public internal(set) var newSessionModel: String?
    public internal(set) var newSessionEffort: String?
    /// The highlighted saved conversation while resuming.
    public internal(set) var newSessionConversationId: String?
    public internal(set) var editingFields: Set<TextInput> = []
    /// Cards whose full detail the user opened (only those may need it to be approved).
    public internal(set) var openedDetails: Set<UUID> = []
    /// What the user picked and typed so far on each pending question card.
    public internal(set) var questionDrafts: [UUID: QuestionDraft] = [:]
    /// What the user has entered on each pending form card, by decision (`AppModel+Approvals`).
    public internal(set) var formDrafts: [UUID: FormCardModel] = [:]
    /// A one-shot request for a card to take the keyboard (`focusCard(id:)`), consumed by
    /// that card. Never set while the user is typing elsewhere.
    public internal(set) var cardFocusRequest: UUID?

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

    /// The selected card, or the first card while none is selected. Nil while the selected
    /// decision is not among `cards` (a search or filter hides it, or it was picked on a
    /// supervisor's review card): the keys never fall back to another card. A card that
    /// leaves moves the selection on through `clampSelection`, not through this.
    public var selectedCard: DecisionCardModel? {
        guard let id = selection.decisionId else { return cards.first }
        return cards.first { $0.id == id }
    }

    /// A session this window just asked the host to start, opened as soon as it appears.
    @ObservationIgnored var awaitingStart: (projectPath: String, since: Date)?
    /// How long a started session may take to appear before it's no longer opened for you.
    static let startOpenWindow: TimeInterval = 30

    // MARK: Agents

    /// The host's agents and each session's lifecycle (model, effort, restart, sign-in).
    public let agents = AgentStore()
    /// The open composer chip menu, if any.
    public internal(set) var composerMenu: ComposerMenu?
    /// Settings → Agents: the agent New session preselects (nil: the host's), and each
    /// agent's model and effort for new sessions (nil fields: the host's).
    public internal(set) var defaultAgentSetting: AgentKind?
    public internal(set) var agentDefaults: [AgentKind: ModelChange] = [:]

    /// The session whose name is being edited in its header (W4-NAME), the text typed so
    /// far, and why the host would refuse it.
    public internal(set) var renamingSessionId: String?
    public var renameDraft = "" {
        didSet { renameError = nil }
    }
    public internal(set) var renameError: String?
    /// New session's optional Name step (W4-NAME).
    public var newSessionName = "" {
        didSet { newSessionNameError = nil }
    }
    /// Why the host would refuse the name typed in New session's Name step.
    public internal(set) var newSessionNameError: String?

    /// The session whose "End session" is waiting for confirmation, if any.
    public internal(set) var endingSessionId: String? {
        didSet { endRequestedAt = endingSessionId == nil ? nil : clock() }
    }
    /// When the confirmation was asked for: a stale one never lets ⌘E end a session.
    @ObservationIgnored var endRequestedAt: Date?
    /// How long "End this session?" waits for its second ⌘E (or a click) before it closes.
    public static let endConfirmWindow: TimeInterval = 5

    public var selectedSession: SessionRowModel? {
        sessionRows.first { $0.id == selection.sessionId }
    }

    /// The shown session's conversation is open in a terminal (`SessionInfo.drive`), which is
    /// on screen. Plain keys then belong to the terminal, so the window's shortcut focus steps
    /// aside; ⌘-shortcuts (menu commands, ⌘T back) still work.
    public var showsLiveTerminal: Bool {
        isShowingSession && selectedSession.map { isInTerminal($0.id) } == true
    }

    /// A text input has the keyboard: the session composer, or a field that reports its
    /// editing (search, a reply, the New session prompt and name, a session's name in its
    /// header or a supervisor picker, a message to the supervisor on a project page), or the
    /// supervisor panel's input. The one check behind both the
    /// window's focus and its shortcut keys; the sign-in sheet's code field is covered by
    /// the sheet taking every key (`handleLoginKey`).
    public var isTextInputFocused: Bool {
        isComposerFocused || isEditingText || supervisorPanel.isFocused
    }

    /// Whether the window's own focus (and so its shortcut keys) should hold the keyboard:
    /// not while the live terminal or a text input has it.
    public var rootTakesKeyboard: Bool {
        !showsLiveTerminal && !isTextInputFocused
    }

    // MARK: Plumbing

    public var onSend: (ClientMessage) -> Void = { _ in }
    /// Asked before an approval is sent (the laptop's app lock); nil sends at once.
    @ObservationIgnored public weak var approvalGate: (any ApprovalGate)?
    /// Signs sensitive requests with this Mac's approval key (`AppModel+Presence`); nil on the Studio.
    @ObservationIgnored public var presenceSigner: (any PresenceSigning)?
    /// Approvals waiting for the user to authenticate.
    @ObservationIgnored var authorizing: Set<UUID> = []
    /// The Git panels and the New session worktree choice.
    public let git = GitPanelModel()
    /// Ports: the sessions' dev servers and this Mac's forwards of them (`PortsModel`).
    public let ports: PortsModel
    /// The Artifacts panel (`Views/Artifacts`); sends through `onSend`.
    /// Where downloaded artifacts go. The shell sets it from its environment before
    /// `artifacts` is first used; until then it is a folder in the temporary directory.
    @ObservationIgnored public private(set) var downloadRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("Octopod-downloads", isDirectory: true)
    @ObservationIgnored public private(set) lazy var artifacts = ArtifactsModel(downloadRoot: downloadRoot) { [weak self] in
        self?.sendScoped($0)
    }

    public func useDownloadRoot(_ root: URL) {
        downloadRoot = root
    }
    /// Sign-in pages the sessions show and this Mac's sign-ins through them (R1-auth).
    @ObservationIgnored public private(set) lazy var signIn = SignInModel(ports: ports, opener: ports.opener)
    /// The composer's attachments and their uploads (`AppModel+Attachments`).
    @ObservationIgnored public internal(set) lazy var attachments = ComposerAttachmentsModel { [weak self] in self?.onSend($0) }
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
    /// Sessions this client saw go (ended here, removed, or missing from a snapshot), newest
    /// last: nothing more is asked about them (`AppModel+GoneSessions`).
    @ObservationIgnored var goneSessions: [String] = []
    /// The sessions of the latest per-session requests, oldest first: an "unknown session"
    /// answer about one that went since is not shown.
    @ObservationIgnored var sessionRequests: [String] = []

    public init(
        now: Date = Date(), clock: @escaping @Sendable () -> Date = { Date() }, ports: PortsModel = PortsModel()
    ) {
        self.now = now
        self.clock = clock
        self.ports = ports
        git.send = { [weak self] in self?.sendScoped($0) }
        ports.send = { [weak self] in self?.sendScoped($0) }
        logos.send = { [weak self] in self?.onSend($0) }
        projectSources.send = { [weak self] in self?.onSend($0) }
        wireSuggestions()
    }

    /// Starts the New session panel from the remembered choices, and remembers new ones.
    public func useSessionDefaults(_ defaults: SessionDefaults) {
        newSessionPermissionMode = defaults.permissionMode
        lastProjectPath = defaults.lastProjectPath
        sessionDefaults = defaults
        git.useDefaults(defaults)
        defaultAgentSetting = defaults.defaultAgent
        agentDefaults = Dictionary(uniqueKeysWithValues: [AgentKind.claude, .codex].map { agent in
            (agent, ModelChange(model: defaults.model(for: agent), effort: defaults.effort(for: agent)))
        })
        useSupervisorPanelMemory(SupervisorPanelMemory(defaults: defaults.defaults))
    }

    // MARK: Inputs

    public func apply(_ message: ServerMessage) {
        ports.apply(message)
        signIn.apply(message)
        switch message {
        case .event(_, let event):
            apply(event)
        case .projects(let list):
            projects = list.sorted { $0.name < $1.name }
            hasProjectList = true
            logos.update(list)
            rebuildProjects()
            if isComposingSession, !projects.contains(where: { $0.path == newSessionProjectPath }) {
                preselectProject()
            }
        case .error(let text):
            suggestionRequestFailed(nil, message: text)
            applyLegacyError(text)
        case .failure(let error):
            suggestionRequestFailed(error.subject?.request, message: error.message)
            applyHostError(error)
        case .timeline(let sessionId, let items, let reset):
            applyTimeline(sessionId: sessionId, items: items, reset: reset)
        case .timelineAppend(let sessionId, let itemId, let offset, let text):
            applyTimelineAppend(sessionId: sessionId, itemId: itemId, offset: offset, text: text)
        case .projectState(let state):
            // A state pushed while the project's run drafts keeps the draft (the host resumes it).
            if !state.busy {
                threadStreams.clear(state.projectPath)
                threadStreams.settle(state.projectPath)
            }
            projectPage?.apply(state)
            applyProjectSuggestions(state)
        case .ideaUpdated(let idea):
            projectPage?.apply(idea)
        case .threadMessage(let message):
            threadStreams.apply(message)
            projectPage?.apply(message)
            supervisorPanel.apply(message)
        case .threadDelta(let thread, let messageId, let offset, let text):
            applyThreadDelta(thread: thread, messageId: messageId, offset: offset, text: text)
        case .threadActivity(let thread, let messageId, let activity):
            applyThreadActivity(thread: thread, messageId: messageId, activity: activity)
        case .supervisorThread(let messages):
            threadStreams.clear(ThreadMessage.globalThread)
            applySupervisorThread(messages)
        case .projectSummary(let summary):
            projectPage?.apply(summary)
        case .supervisorBudget(let budget):
            applySupervisor(budget: budget)
            dashboardData.budget = budget
        case .newSessionDraft(let path, let prompt, let brief, let origin):
            // A brief's draft answers this client's act on its card: it starts as the card showed
            // it. One this client did not ask for opens nothing.
            guard let brief, let origin else { return applyDraft(projectPath: path, prompt: prompt) }
            _ = startProposedBrief(projectPath: path, brief: brief, origin: origin)
        case .boardState, .goalUpdated, .goalRemoved, .goalsOrdered:
            _ = board.apply(message)
            boardArrivedForPage()
        case .memoryNotes(let notes, let more):
            supervisorPage.memory.apply(notes: notes, more: more, now: clock())
        case .proposalUpdated(let proposal):
            assistantCards.apply(proposal)
        case .globalNotes(let notes):
            assistantCards.apply(globalNotes: notes)
        case .changes, .fileDiff, .fileChunk:
            applyReview(message)
        case .suggestions(let items, let more, let mutes):
            suggestions.apply(items: items, more: more, mutes: mutes)
        case .updateProgress(let id, let state, let logTail):
            applySuggestionProgress(id: id, state: state, logTail: logTail)
        case .pong, .ports, .forwardAuthorized, .signInLinks, .linePart:
            // Pongs never leave the connection, `ports` keeps the port lists, and a forward
            // is only ever authorized for `mc-relay`, which asked for it.
            return
        case .gitActionResult(let result):
            git.apply(message)
            showToast(result.succeeded ? .info : .error, CardText.plain(result.message, maxLength: Limits.toast))
        case .gitInfo, .gitActionPreview:
            git.apply(message)
        case .health(let health):
            dashboardData.health = health
        case .agentInventory, .conversations, .sessionLifecycle, .loginPrompt, .loginCompleted, .loginFailed,
             .signInTerminal, .agentUpdate:
            applyAgentMessage(message)
        case .artifacts, .artifactChunk, .artifactPrepared, .artifactError:
            artifacts.apply(message)
        case .attachmentProgress, .attachmentStored, .attachmentError:
            attachments.apply(message)
        case .housekeeping(let report):
            applyHousekeeping(report)
        case .housekeepingResult(let result):
            applyHousekeeping(result)
        case .projectLogo(let logo):
            logos.apply(logo)
        case .projectLogoCandidates(let path, let items):
            logos.apply(candidates: items, of: path)
        case .projectSources, .projectSourcePreview, .directoryListing:
            _ = projectSources.apply(message)
            flushQueuedProjectAdd()
        case .sessionCatalog(let catalog):
            applyCatalog(catalog)
            rebuildPaletteIndex(for: catalog.sessionId)
            refreshMentionIndex(for: catalog.sessionId)
        case .inputState(let sessionId, let clientId, let state):
            applyInputState(sessionId: sessionId, clientId: clientId, state: state)
        case .commandOutput(let sessionId, let command, let output, let requestId):
            applyCommandOutput(sessionId: sessionId, command: command, output: output, requestId: requestId)
        case .fileMatches(let sessionId, let requestId, let items):
            applyFileMatches(sessionId: sessionId, requestId: requestId, items: items)
        case .lingeringSessions(let list):
            applyLingering(list)
        case .lingeringCheckFailed(let failed):
            applyLingeringCheck(failed: failed)
        case .configChangeState(let messageId, let state):
            supervisorPanel.configChanges[messageId] = state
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
        selection.projectPath = nil
    }

    public func apply(_ event: HostEvent) {
        switch event {
        case .snapshot(let newSessions, let newPending, let resolved, _):
            linkReset()
            // The host lists them again after its snapshot when there are any.
            lingering = LingeringStore()
            let listed = Set(newSessions.map(\.id))
            noteGone(sessions.map(\.id).filter { !listed.contains($0) })
            listed.forEach(noteBack)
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
            noteBack(session.id)
            noteSessionUsage(session)
            if isNew {
                openIfJustStarted(session)
            }
            retryUnavailableTimeline(for: session)
        case .sessionRemoved(let id):
            sessions.removeAll { $0.id == id }
            noteGone([id])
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
        agents.keepLifecycles(of: Set(sessions.map(\.id)))
        noteAgentTasks()
        reconcileTimelines()
        reconcileHandoff()
        rebuild(userInitiated: false)
        syncWatch()
        flushQueueIfLive()
        reconcileFocus()
    }

    public func apply(_ state: ConnectionState) {
        let wasConnected = connection == .connected
        connection = state
        syncWatch()
        if state == .connected {
            linkRestored()
            flushQueueIfLive()
            if !wasConnected {
                logos.linkRestored()
                resubscribeProjectPage()
                resubscribeSupervisorPanel()
                resubscribeSuggestions()
                syncBoardSubscription()
                syncMemorySubscription()
            }
        } else {
            // A failed link disables the composer, and its picker with it.
            if case .failed = state { closeMentionPicker() }
            linkLost()
            suggestionsLinkLost()
            handoffLinkLost()
            housekeepingLinkLost()
            boardLinkLost()
            memoryLinkLost()
            assistantCards.linkLost()
            linkReset()
        }
    }

    /// Hides a card the user just decided until the host confirms the verdict.
    /// `resendable` is false for a verdict that carried more than a verdict and a message (a
    /// scope, a form's values, a mode switch, a presence proof, a question's answers) or sits
    /// on a plan or a form: such a verdict is never re-sent after a lost link (`retryLostVerdicts`).
    func removeOptimistically(_ record: DecisionRecord, verdict: Verdict, message: String?, resendable: Bool) {
        inFlight[record.id] = InFlightVerdict(record: record, verdict: verdict, message: message, resendable: resendable)
        pending.removeAll { $0.id == record.id }
        rebuild(userInitiated: true)
        reconcileFocus()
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
        decided = Self.capped(decided)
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
        decided = Self.capped(merged.map(\.element))
    }

    /// At most `decidedLimit` of each kind, in order: what rules decided or expired (the
    /// feed) and what the user decided are capped apart, so neither crowds out the other.
    static func capped(_ records: [DecisionRecord]) -> [DecisionRecord] {
        var counts = (automatic: 0, user: 0)
        return records.filter { record in
            if DecidedRowModel.isAutomatic(record.decidedBy) {
                counts.automatic += 1
                return counts.automatic <= decidedLimit
            }
            counts.user += 1
            return counts.user <= decidedLimit
        }
    }

    /// A snapshot that still lists a decision whose verdict is in flight means the verdict
    /// may have been lost with the old connection. A plain verdict (`resendable`) on a record
    /// the snapshot lists unchanged, which `admitted` still accepts, is re-sent once (deciding
    /// is idempotent on the host). Anything else, or a second loss, is never sent again: the
    /// card comes back (with its form draft) and a toast asks the user to decide again.
    private func retryLostVerdicts(_ newPending: [DecisionRecord]) {
        for record in newPending {
            guard let entry = inFlight[record.id] else { continue }
            let unchanged = entry.record == record
            if entry.resent || !entry.resendable || !unchanged
                || Self.admitted(.empty, for: record, verdict: entry.verdict) == nil {
                restoreLost(entry)
                showToast(.error, Self.lostMessage(record))
            } else {
                inFlight[record.id] = entry.resending()
                onSend(.decide(id: record.id, verdict: entry.verdict, message: entry.message))
            }
        }
    }

    /// Brings a lost verdict's card back as the user left it: its form and question drafts were
    /// kept while it was in flight, and a note it carried (Keep planning, a reply) is the reply
    /// draft again, unless the user is replying to something else by now.
    private func restoreLost(_ entry: InFlightVerdict) {
        inFlight[entry.record.id] = nil
        guard let note = entry.message, !isReplying else { return }
        selection.decisionId = entry.record.id
        selection.reviewReplyId = nil
        replyDraft = note
        isReplying = true
    }

    static func newDeviceMessage(_ device: ClientDevice) -> String {
        "A new device connected from \(device.address). Review it in Settings › Security on the Studio."
    }

    static func lostMessage(_ record: DecisionRecord) -> String {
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

    /// Clears toast `id` after `delay` unless the task is cancelled first (the view went
    /// away) or a newer toast replaced it. An Undo toast keeps its own deadline instead.
    public func autoDismissToast(id: UUID, after delay: Duration = .seconds(4)) async {
        guard (try? await Task.sleep(for: delay)) != nil, let shown = toast, shown.id == id, !shown.canUndo else { return }
        toast = nil
    }

    public func tick() {
        now = clock()
        refreshReconnectChip()
        expireModeChanges()
        expireCommands()
        pruneQueue()
        rebuildAttention()
        trimTimelines()
        suggestionsTick()
    }

    /// Advances `now` every `interval` until the task is cancelled.
    public func runClock(interval: Duration = .seconds(1)) async {
        while (try? await Task.sleep(for: interval)) != nil {
            tick()
        }
    }
}
