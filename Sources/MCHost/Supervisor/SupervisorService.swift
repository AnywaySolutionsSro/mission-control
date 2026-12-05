import CryptoKit
import Foundation
import MCProtocol

/// The project-page supervisor: summaries, ideas and a discussion thread per project, made
/// by the Anthropic Messages API under a hard monthly budget. Read-and-propose only: it
/// never edits files or runs commands, and starts, messages or controls a session only on
/// the user's click or inside a standing grant the user gave (`GrantExecutor`). Accepting an idea hands the client
/// a New Session draft, or (`startsSession`) only records that the user started it; in the
/// thread its mutating tools (`ProposalTools`) only propose: a session, a logo, a message
/// to a session, each of which the user acts on, or not.
///
/// One run per project at a time, on demand (a daily digest hook exists, nothing calls it
/// by default). Clients subscribe per project with `openProject`; later updates reach them
/// through their `ClientOutbox`.
///
/// Its own initiative loop (`SupervisorService+Initiative`) runs free, deterministic checks
/// at quiet moments and keeps the suggestions feed; they need no API key.
public actor SupervisorService {
    public static let maxThreadMessageBytes = 16 << 10
    public static let maxSummaryBytes = 16 << 10
    static let maxDismissReasonBytes = 500
    /// The answer to an `addSupervisorNote` whose text is over `SupervisorNoteLimits.maxBytes`.
    static let longNoteRefusal = "a note is at most \(SupervisorNoteLimits.maxBytes) bytes"
    static let maxStateThreadBytes = 192 << 10
    static let maxStateIdeas = 24
    static let minBackoff: TimeInterval = 60
    static let maxBackoff: TimeInterval = 900

    let ledger: SupervisorStore
    let sessions: Store
    /// The brain that answers every run (`Brain/SupervisorBrain.swift`): one for the service's
    /// life, so `stopTurn` reaches a turn in flight. Today an `APIBrain` over the Anthropic
    /// client; the service reads only its events.
    let brain: any SupervisorBrain
    let keys: any APIKeyProvider
    let gatherer: ProjectContextGatherer
    let projects: @Sendable () async -> [ProjectInfo]?
    let timeline: @Sendable (String) async -> [String]
    /// What the app's read tools may ask the engine (`SupervisorTools`).
    let app: SupervisorAppAccess
    let clock: @Sendable () -> Date
    let calendar: Calendar
    let log: @Sendable (String) -> Void

    var config: SupervisorBudgetConfig
    /// The home folder the run's tools read below and write as "~" (the doctor reads the
    /// agents' config there). Given by whoever builds the service; empty means none, and
    /// then the doctor's tools refuse. Never looked up here.
    let home: String
    /// SHA-256 of the key the API last rejected; a different key clears it.
    var rejectedKey: String?
    var billingStop: (reason: String, until: Date)?
    var backoffUntil: Date?
    var backoff: TimeInterval = 0
    var subscribers: [String: [UUID: ClientOutbox]] = [:]
    var busy: Set<String> = []
    var runs: [UUID: Task<Void, Never>] = [:]
    var lastBudget: SupervisorBudget?
    /// What each finished session left to review, as last counted (`SupervisorService+Review`).
    var reviewCounts = ReviewCounts()
    /// The review counts in flight, per session, and those waiting their turn.
    var reviewTasks: [String: Task<Void, Never>] = [:]
    var reviewQueue: [SessionInfo] = []
    /// Raised by `cancelReviewCounts`, so a count started before it is not kept.
    var reviewGeneration = 0
    /// The initiative checks' schedule and the feeds last sent.
    var initiative: InitiativeState
    nonisolated let initiativeLoop: InitiativeLoop
    /// Runs a suggested update on the user's click (`SupervisorService+Initiative`); nil when
    /// the service runs no checks. `updateChecks` are the checks it runs again first.
    let updates: UpdateRunner?
    let updateChecks: [any InitiativeCheck]
    /// The id of the update running now, and its task.
    var updating: String?
    var updateTask: Task<Void, Never>?
    /// The whole feed last sent to the clients that opened it (`openSuggestions`).
    var sentHome: ServerMessage?
    /// The events each thread has not been told yet, and what the last look at the board saw
    /// (`SupervisorService+Events`).
    var inbox = EventInbox()
    var followWatch = FollowWatch()
    /// The wake running for each project, and the wakes that gave way to a typed message.
    var wakeRuns: [String: UUID] = [:]
    var yieldedWakes: Set<UUID> = []
    /// The briefing running, and the briefings that gave way to a typed message
    /// (`SupervisorService+Briefing`).
    var briefingRun: UUID?
    var yieldedBriefings: Set<UUID> = []
    /// Bumped by every message the user types, before its first suspension. A wake or a
    /// briefing reads it before it decides and starts only if it is unchanged right before
    /// its launch: the user comes first.
    var userClaims = 0
    /// The keys (a project's path, the panel's) of the runs the user asked for that are in flight.
    var userRuns: Set<String> = []
    /// How a proposal a grant covers is sent (`GrantExecutor`); never handed to the brain's tools.
    let grantRequests: GrantRequests
    /// The grant carrying out each proposal now (`SupervisorService.doneBy`), and the proposals
    /// being offered to the grants.
    var grantActs: [UUID: UUID] = [:]
    /// The brief starts a grant claimed, by proposal: only that grant's engine request uses them.
    var grantClaims: [UUID: UUID] = [:]
    /// Grants revoked with "Revoke and interrupt": a start of theirs still on its way is
    /// interrupted once its session is recorded.
    var interruptOnStart: Set<UUID> = []
    /// Messages sent under a grant, so a raw `sendText` of the same text from an older client's
    /// card is refused (`GrantedReplies`).
    nonisolated let grantedReplies = GrantedReplies()
    var grantTasks: [UUID: Task<Void, Never>] = [:]
    /// When the history was last swept (`pruneHistoryIfDue`); nil before the first sweep.
    var lastHistoryPrune: Date?
    /// The run that holds each thread and the brain thread it answers in, the runs the user
    /// stopped, and the reply each thread is drafting (`SupervisorService+Streaming`).
    var threadRuns: [String: (id: UUID, key: ThreadKey)] = [:]
    var stoppedRuns: Set<UUID> = []
    var drafts: [String: ThreadDraft] = [:]
    /// The flush each thread's draft waits for (text its pace held back), and the sleep it
    /// waits with; tests pass a virtual one (`useDraftSleep`).
    var draftFlushes: [String: Task<Void, Never>] = [:]
    var draftSleep: @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) }

    /// `projects` lists the projects the host knows (only those can be opened);
    /// `timeline` gives recent conversation excerpts of a project's sessions, when available.
    /// With `initiativeFolder` the service runs its initiative checks there (the app's own
    /// host); without it, none run and the feed only reads the store. `home` is the user's
    /// home folder for the run's tools and the environment check; it has no default that
    /// looks one up. `git` is the
    /// host's git (`GitTools`), which `runner` runs; it has no default either.
    public init(
        store: Store, keys: any APIKeyProvider, budget: SupervisorBudgetConfig,
        projects: @escaping @Sendable () async -> [ProjectInfo]?,
        timeline: @escaping @Sendable (String) async -> [String] = { _ in [] },
        app: SupervisorAppAccess = SupervisorAppAccess(),
        runner: any ProcessRunning = SystemProcessRunner(),
        git: GitTools,
        clock: @escaping @Sendable () -> Date = { Date() },
        calendar: Calendar = .current,
        log: @escaping @Sendable (String) -> Void = { _ in },
        initiativeFolder: URL? = nil,
        home: String = "",
        grants: GrantRequests = .none
    ) {
        self.init(
            store: store, keys: keys, budget: budget, projects: projects, timeline: timeline, app: app, runner: runner,
            git: git, http: URLSessionExchanger(), clock: clock, calendar: calendar, log: log, home: home, grants: grants,
            initiative: initiativeFolder.flatMap {
                InitiativeSetup.standard(
                    app: app, folder: $0, sources: .stored(home: home, projects: projects, store: store), log: log)
            })
    }

    init(
        store: Store, keys: any APIKeyProvider, budget: SupervisorBudgetConfig,
        projects: @escaping @Sendable () async -> [ProjectInfo]?,
        timeline: @escaping @Sendable (String) async -> [String], app: SupervisorAppAccess = SupervisorAppAccess(),
        runner: any ProcessRunning, git: GitTools,
        http: any HTTPExchanging, clock: @escaping @Sendable () -> Date, calendar: Calendar,
        log: @escaping @Sendable (String) -> Void, home: String = "", grants: GrantRequests = .none,
        initiative setup: InitiativeSetup? = nil, brain: (any SupervisorBrain)? = nil
    ) {
        self.home = home
        grantRequests = grants
        ledger = SupervisorStore(store: store)
        sessions = store
        self.brain = brain ?? APIBrain(agent: SupervisorAgent(client: AnthropicClient(http: http), keys: keys))
        self.keys = keys
        gatherer = ProjectContextGatherer(runner: runner, tools: git)
        self.projects = projects
        self.timeline = timeline
        self.app = app
        self.clock = clock
        self.calendar = calendar
        self.log = log
        config = budget
        initiative = Self.initiativeState(setup, store: store, now: clock(), log: log)
        initiativeLoop = InitiativeLoop(groups: setup?.groups ?? ProcessGroups())
        updates = setup.map { UpdateRunner.standard(checks: $0.runner, tools: $0.tools) }
        updateChecks = setup?.checks ?? []
        do {
            try ledger.abandonInFlight(at: clock())
        } catch {
            log("supervisor: could not settle runs left in flight: \(error)")
        }
        do {
            // The proposal tables, revisions included, exist before any start reads them.
            try ProposalStore(store: store).prepare()
            let stale = try ProposalStore(store: store).sweepLeftClaims(at: clock())
            if !stale.isEmpty { log("supervisor: \(stale.count) proposal start(s) left by a stopped host turned stale") }
        } catch {
            log("supervisor: could not prepare the proposal tables: \(error)")
        }
        do {
            try SupervisorStore(store: store).pruneHistory(now: clock())
            lastHistoryPrune = clock()
        } catch {
            log("supervisor: cannot prune the history: \(error)")
        }
        // The loop holds the service weakly: it ends with it.
        if let sleep = setup?.sleep {
            initiativeLoop.start { [weak self] in
                while !Task.isCancelled {
                    await sleep()
                    guard !Task.isCancelled, let service = self else { return }
                    await service.initiativeTick()
                }
            }
        }
    }

    deinit {
        initiativeLoop.stop()
        for task in reviewTasks.values { task.cancel() }
    }

    /// New budget settings (from Settings). Also clears a billing stop: the user has seen it.
    public func reconfigure(budget: SupervisorBudgetConfig) async {
        let grantsWereOn = config.grantsEnabled
        config = budget
        billingStop = nil
        await broadcastBudget()
        // Switching grants off ends every live grant; either way every client hears it.
        if grantsWereOn, !budget.grantsEnabled { endAllGrants(because: "grants were switched off") }
        // Switched on again: nothing stored before comes back to life.
        if !grantsWereOn, budget.grantsEnabled { endAllGrants(because: "grants were switched on again") }
        if grantsWereOn != budget.grantsEnabled { broadcastGrants() }
    }

    // MARK: - Client messages

    /// Replies for the requesting client; later updates go through `client`.
    public func handle(_ message: ClientMessage, client: ClientOutbox?) async -> [ServerMessage] {
        switch message {
        case .openProject(let path):
            guard let client else { return [.error("no client channel")] }
            guard let project = await project(path) else { return [.error(HostErrorText.unknownProject)] }
            subscribers[project.path, default: [:]][client.id] = client
            resumeDraft(project.path, for: client.id)
            do {
                let state = try state(of: project.path)
                initiative.sentFeeds[project.path] = state.suggestions
                return [.projectState(state), .supervisorBudget(await budget())]
                    + proposalReplies(for: state.thread, in: project.path)
            } catch {
                return [.error(HostErrorText.storeFailure)]
            }
        case .closeProject(let path):
            subscribers[path]?[client?.id ?? UUID()] = nil
            return []
        case .refreshProjectSummary(let path):
            return await start(.summary, path: path, origin: .onDemand, client: client)
        case .requestIdeas(let path):
            return await start(.ideas, path: path, origin: .onDemand, client: client)
        case .acceptIdea(let id, let startsSession):
            return accept(id, startsSession: startsSession == true)
        case .dismissIdea(let id, let reason):
            return dismiss(id, reason: reason)
        case .dismissProposal(let id, let path):
            return dismissProposal(id, projectPath: path)
        case .sendThreadMessage(let path, let text, let ideaId):
            return await send(text, path: path, ideaId: ideaId, client: client)
        case .addSupervisorNote(let path, let text, _):
            // The user's own words: bounded here, cleaned by the store (`SupervisorNotesStore`).
            guard text.utf8.count <= SupervisorNoteLimits.maxBytes else { return [.error(Self.longNoteRefusal)] }
            return await addNote(text, projectPath: path)
        case .deleteSupervisorNote(let path, let id, _):
            return await deleteNote(id, projectPath: path)
        case .openSupervisor, .closeSupervisor, .sendSupervisorMessage:
            // The panel's global thread (`SupervisorService+Global`).
            return await handleGlobal(message, client: client)
        case .stopSupervisorTurn, .newSupervisorConversation:
            return await handleStreaming(message)
        case .openBoard, .closeBoard, .saveGoal, .setStep, .removeGoal, .followGoal, .orderGoals:
            return await handleBoard(message, client: client)
        case .reviseBrief(let id, let index, let revised):
            return await reviseBrief(id, brief: index, revised)
        case .openGrants, .giveGrant, .revokeGrants, .auditEntries:
            // Standing grants (`SupervisorService+Grants`).
            return await handleGrants(message, client: client)
        case .actOnProposal(let id, let selection, let proof):
            return await actOnProposal(id, selection: selection, proof: proof, client: client)
        case .dismissProposalRecord(let id):
            return dismissProposalRecord(id)
        case .editNote(let id, let text, _):
            return editNote(id, text: text)
        case .confirmNote(let id, _):
            return confirmNote(id)
        case .openMemory, .closeMemory:
            return await handleMemory(message, client: client)
        case .supervisorHelping:
            return await helpingReply()
        case .openSuggestions, .closeSuggestions, .dismissSuggestion, .snoozeSuggestion, .muteSuggestions,
             .runSuggestedUpdate, .openSoftwareUpdate:
            // The suggestions feed (`SupervisorService+Initiative`).
            return await handleSuggestions(message, client: client)
        default:
            return [.error("not a supervisor message")]
        }
    }

    /// The hook point for a daily digest: a scheduled summary (refused past the warning
    /// threshold). Nothing calls it by default. `nil` when it started, else why not.
    public func digest(projectPath: String) async -> String? {
        guard case .error(let reason)? = await start(.summary, path: projectPath, origin: .scheduled, client: nil).first
        else { return nil }
        return reason
    }

    public func budgetSnapshot() async -> SupervisorBudget {
        await budget()
    }

    func project(_ path: String) async -> ProjectInfo? {
        await projects()?.first { $0.path == path }
    }

    /// The project's state, bounded so it always fits one protocol line (1 MiB, with room for
    /// JSON escaping): the newest ideas, the latest messages within a byte budget, and the
    /// project's suggestions (at most 50 short items).
    func state(of path: String, feed: [Suggestion]? = nil) throws -> ProjectSupervisorState {
        var budget = Self.maxStateThreadBytes
        let thread = try ledger.thread(projectPath: path).reversed().prefix { message in
            budget -= message.body.utf8.count + Self.actionBytes(message.action)
            return budget >= 0
        }
        let feed = feed ?? suggestions(projectPath: path).items
        return ProjectSupervisorState(
            projectPath: path, summary: try ledger.latestSummary(projectPath: path),
            ideas: Array(try ledger.openIdeas(projectPath: path).prefix(Self.maxStateIdeas)),
            thread: thread.reversed(), busy: busy.contains(path), notes: notes(projectPath: path), suggestions: feed)
    }

    /// The bytes an action adds to a message in the state.
    static func actionBytes(_ action: ThreadAction?) -> Int {
        switch action {
        case .startSession(_, let prompt): prompt.utf8.count
        // Thumbnails travel as base64.
        case .chooseProjectLogo(_, let candidates): candidates.reduce(0) { $0 + $1.relativePath.utf8.count + $1.thumbnail.count * 4 / 3 }
        case .replyToSession(_, let text): text.utf8.count
        case .cleanUp(let items): items.reduce(0) { $0 + $1.path.utf8.count * 2 + $1.note.utf8.count + 96 }
        case .saveNote(let projectPath, let text, _, let reason, _):
            projectPath.utf8.count + text.utf8.count + (reason?.utf8.count ?? 0)
        case .sessionControl(let sessionId, let control, let reason): sessionId.utf8.count + reason.utf8.count + bytes(of: control)
        case .reviewDecision(_, _, let reason): reason.utf8.count + 64
        case .gitAction(.session(let id), _): id.utf8.count + 64
        case .gitAction(.project(let path), _): path.utf8.count + 64
        case .savePlan(let draft):
            draft.steps.reduce(draft.goalTitle.utf8.count + (draft.projectPath?.utf8.count ?? 0)) {
                $0 + $1.title.utf8.count + ($1.note?.utf8.count ?? 0) + $1.dependsOn.count * dependencyBytes + stepOverheadBytes
            }
        case .startBrief(let brief): bytes(of: brief)
        case .startBriefs(let briefs): briefs.reduce(0) { $0 + bytes(of: $1) }
        case .retireNote(_, let reason, let replacement): reason.utf8.count + (replacement?.utf8.count ?? 0) + 64
        case .giveGrant(let grant): grant.projectPath.utf8.count + briefOverheadBytes
        case .configChange(let files, let folder, let projectPath):
            files.reduce(folder.utf8.count + (projectPath?.utf8.count ?? 0)) {
                $0 + $1.target.utf8.count + $1.displayPath.utf8.count + $1.diff.utf8.count + configFileOverheadBytes
            }
        // A sample and a command are mostly quotes and backslashes in the worst case: twice their bytes as JSON.
        case .hookTest(_, let event, let command, let source, let sample, _):
            event.utf8.count + 2 * (command.utf8.count + sample.utf8.count) + source.utf8.count + briefOverheadBytes
        case .unknown, nil: 0
        }
    }

    /// Room for a draft step's id (a UUID in quotes), its workflow and its five keys.
    static let stepOverheadBytes = 128
    /// Room for one dependency of a draft step: a position of at most two digits and a comma.
    static let dependencyBytes = 3
    /// Room for a brief's (or a grant's) ids, names and keys.
    static let briefOverheadBytes = 192
    /// Room for a config file's two hashes, its flags and its keys.
    static let configFileOverheadBytes = 256

    /// The config change the supervisor proposed in message `messageId` of the global thread
    /// (where the doctor answers), as the host stored it; nil for an unknown message, one of
    /// a project's thread, the user's, or one proposing anything else.
    public nonisolated func configChange(messageId: UUID) throws -> (files: [ConfigFileChange], backupFolder: String, projectPath: String?)? {
        guard let message = try ledger.message(id: messageId, projectPath: Self.globalKey), message.role == .supervisor,
              case .configChange(let files, let folder, let projectPath)? = message.action else { return nil }
        return (files, folder, projectPath)
    }

    /// The text a brief carries, plus room for the rest.
    private static func bytes(of brief: SessionBrief) -> Int {
        brief.title.utf8.count + brief.prompt.utf8.count + (brief.model?.utf8.count ?? 0) + (brief.effort?.utf8.count ?? 0)
            + briefOverheadBytes
    }

    /// The text a session control carries, plus room for its keys.
    private static func bytes(of control: SessionControl) -> Int {
        switch control {
        case .interrupt, .resume: 32
        case .compact(let instructions): (instructions?.utf8.count ?? 0) + 32
        case .setModel(let model, let effort): (model?.utf8.count ?? 0) + (effort?.utf8.count ?? 0) + 48
        case .stopTask(let id): id.utf8.count + 32
        }
    }

    /// The projects the host lists; none when it cannot list them.
    func listedProjects() async -> [ProjectInfo] {
        await projects() ?? []
    }

    /// The decisions the app's read tools list: those waiting, then the latest decided.
    func recentDecisions() -> [DecisionRecord] {
        (try? sessions.pendingDecisions() + sessions.recentResolved(limit: Self.contextDecisionLookup)) ?? []
    }

    private func accept(_ id: UUID, startsSession: Bool) -> [ServerMessage] {
        do {
            guard let idea = try ledger.idea(id: id) else { return [.error("unknown idea")] }
            guard idea.status != .dismissed else { return [.error("the idea was dismissed")] }
            try ledger.setStatus(.accepted, of: id, reason: nil, at: clock())
            if let updated = try ledger.idea(id: id) { broadcast(.ideaUpdated(updated), to: idea.projectPath) }
            guard !startsSession else { return [] }
            return [.newSessionDraft(projectPath: idea.projectPath, prompt: idea.proposedPrompt ?? idea.title)]
        } catch {
            return [.error(HostErrorText.storeFailure)]
        }
    }

    func dismiss(_ id: UUID, reason: String?) -> [ServerMessage] {
        do {
            guard let idea = try ledger.idea(id: id) else { return [.error("unknown idea")] }
            let cleaned = reason.map { SupervisorText.line($0, maxBytes: Self.maxDismissReasonBytes) }
            try ledger.setStatus(.dismissed, of: id, reason: cleaned?.isEmpty == false ? cleaned : nil, at: clock())
            if let updated = try ledger.idea(id: id) { broadcast(.ideaUpdated(updated), to: idea.projectPath) }
            return []
        } catch {
            return [.error(HostErrorText.storeFailure)]
        }
    }

    private func send(_ text: String, path: String, ideaId: UUID?, client: ClientOutbox?) async -> [ServerMessage] {
        userClaims &+= 1
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [.error("empty message")] }
        guard text.utf8.count <= Self.maxThreadMessageBytes else { return [.error("message too long")] }
        guard !SupervisorText.hasHiddenScalars(text) else { return [.error("invalid characters")] }
        guard let project = await project(path) else { return [.error(HostErrorText.unknownProject)] }
        do {
            if let ideaId {
                guard let idea = try ledger.idea(id: ideaId), idea.projectPath == path else { return [.error("unknown idea")] }
            }
        } catch {
            return [.error(HostErrorText.storeFailure)]
        }
        // A wake of the project never refuses the user's message: it gives way once the message is admitted.
        if let refusal = await refusal(path: path, origin: .onDemand, yieldingWake: true) { return [.error(refusal)] }
        // From the refusal to `takeWake` nothing suspends; from there the project stays busy for this message.
        let message = ThreadMessage(id: UUID(), projectPath: path, role: .user, body: text, at: clock(), ideaId: ideaId)
        do {
            try ledger.insert(message, runId: nil)
        } catch {
            return [.error(HostErrorText.storeFailure)]
        }
        if takeWake(path) { await brain.cancel(thread: .project(path)) }
        broadcast(.threadMessage(message), to: path)
        let replies = launch(.chat(message), project: project, origin: .onDemand, client: client)
        guard replies.isEmpty else {
            busy.remove(path)
            return replies
        }
        // A briefing gives way too, once the message runs.
        await yieldBriefing()
        return []
    }

    // MARK: - Pushing

    /// The client's connection closed: it is no longer subscribed to any project. A run it
    /// started still finishes and is kept for whoever opens the project next.
    public func clientGone(_ clientId: UUID) {
        for path in subscribers.keys {
            subscribers[path]?[clientId] = nil
        }
        cancelUnwatchedReviewCounts()
    }

    func broadcast(_ message: ServerMessage, to path: String) {
        for (id, client) in subscribers[path] ?? [:] where !client.send(message) {
            subscribers[path]?[id] = nil
        }
    }

    /// Sends the budget to every subscribed client when it changed.
    func broadcastBudget() async {
        let budget = await budget()
        guard budget != lastBudget else { return }
        lastBudget = budget
        var sent: Set<UUID> = []
        // A client that opened only the board is not shown the budget.
        for (path, clients) in subscribers where path != Self.boardKey {
            for (id, client) in clients where !sent.contains(id) {
                sent.insert(id)
                if !client.send(.supervisorBudget(budget)) { subscribers[path]?[id] = nil }
            }
        }
    }

    // MARK: - Budget

    func currentPeriod() -> DateInterval? {
        config.validBillingDay.map { BudgetPolicy.period(containing: clock(), billingDay: $0, calendar: calendar) }
    }

    func budgetInputs() async -> BudgetPolicy.Inputs {
        let key = await keys.apiKey()
        let usable = APIKeyCheck.isUsable(key)
        if let stop = billingStop, clock() >= stop.until { billingStop = nil }
        let spent = currentPeriod().map { period in
            do {
                return try ledger.spent(in: period)
            } catch {
                // Fail closed: an unreadable ledger reads as the whole cap spent.
                log("supervisor: cannot read the ledger: \(error)")
                return SupervisorBudgetConfig.creditUSD
            }
        } ?? 0
        return BudgetPolicy.Inputs(
            hasKey: usable, keyRejected: usable && rejectedKey != nil && Self.fingerprint(key!) == rejectedKey,
            billingStop: billingStop?.reason, config: config, spentUSD: spent)
    }

    func budget() async -> SupervisorBudget {
        let inputs = await budgetInputs()
        var (state, reason) = BudgetPolicy.state(inputs)
        // A stuck scheduled run is said where the budget is shown (Settings › Supervisor).
        if state == .active, config.scheduledIdeas, stuckScheduledRun() { reason = Self.stuckScheduledReason }
        let period = currentPeriod() ?? DateInterval(start: clock(), duration: 0)
        return SupervisorBudget(
            state: state, monthlyCapUSD: config.effectiveCapUSD ?? 0, spentUSD: inputs.spentUSD,
            periodStart: period.start, periodEnd: period.end, reason: reason, today: unattendedToday())
    }

    static func fingerprint(_ key: String) -> String {
        SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Stopping a turn

    /// Stops the turn in flight for `thread`, if any. This is the only way the service stops
    /// a turn: it asks the brain, which ends the turn with `.failed` once its request is
    /// settled, and the run then finishes as any failed run does. The service never cancels
    /// the task that reads a turn's events: a stream cut on the reading side ends as "stopped
    /// before it answered" at once, and the run would be finished before its last request
    /// was settled in the ledger.
    func stopTurn(thread: ThreadKey) async {
        await brain.cancel(thread: thread)
    }

    // MARK: - Test hooks

    /// Waits for every run in flight to finish.
    func waitForRuns() async {
        while let task = runs.values.first {
            await task.value
        }
    }

    var subscriberCount: Int { subscribers.values.reduce(0) { $0 + $1.count } }
}
