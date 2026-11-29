import Foundation
import MCProtocol
import Synchronization

/// How the service runs its initiative checks (spec §17, ruling R42): which checks, the
/// runner and tool locator they use, and how its loop waits between ticks.
struct InitiativeSetup: Sendable {
    /// The app's loop ticks this often.
    static let tickInterval: Duration = .seconds(300)

    var checks: [any InitiativeCheck]
    var runner: any ProcessRunning
    var tools: ToolLocator
    /// Waits until the next tick; returns early when the loop is cancelled.
    var sleep: @Sendable () async -> Void

    /// The app's checks, each on a runner with its own limits (`CheckLimits`; `softwareupdate`
    /// 180 s), with a fixed `PATH`.
    static func standard(app: SupervisorAppAccess) -> InitiativeSetup {
        let runner = FixedPathRunner(base: SystemProcessRunner(timeout: CheckLimits.timeout, outputLimit: CheckLimits.outputLimit))
        let macOS = SystemProcessRunner(timeout: .seconds(MacOSUpdateCheck.timeout), outputLimit: CheckLimits.outputLimit)
        return InitiativeSetup(
            checks: standardChecks(app: app, macOSRunner: macOS), runner: runner, tools: ToolLocator(),
            sleep: { try? await Task.sleep(for: tickInterval) })
    }

    /// The package checks, then macOS updates, disk pressure and clean-up to review.
    static func standardChecks(app: SupervisorAppAccess, macOSRunner: any ProcessRunning) -> [any InitiativeCheck] {
        [BrewCheck(), NpmCheck(), PnpmCheck(), PipCheck(), MacOSUpdateInitiative(runner: macOSRunner),
         DiskPressureInitiative(volume: app.volume), CleanupReviewInitiative(report: app.housekeepingReport)]
    }
}

/// What the service keeps of its initiative loop.
struct InitiativeState: Sendable {
    /// Nil when the service runs no checks (then the feed only reads the store).
    var runner: InitiativeRunner?
    var schedule: CheckSchedule
    /// True while a tick runs: ticks never overlap.
    var ticking = false
    /// The feed each subscribed project was last sent.
    var sentFeeds: [String: [Suggestion]] = [:]
}

/// The loop's task, kept outside the actor's isolation so `init` can store it and `deinit`
/// can cancel it.
final class InitiativeLoop: Sendable {
    private let task = Mutex<Task<Void, Never>?>(nil)

    func start(_ body: @escaping @Sendable () async -> Void) {
        task.withLock { $0 = Task(priority: .utility, operation: body) }
    }

    func cancel() {
        task.withLock { $0?.cancel() }
    }
}

/// The checks' last runs, kept across restarts. Not a numbered migration: every access first
/// runs `schema`, which is idempotent (as `SupervisorNotesStore`).
enum InitiativeRuns {
    static let schema = """
        CREATE TABLE IF NOT EXISTS supervisor_initiative_runs (
            id TEXT PRIMARY KEY NOT NULL,
            at REAL NOT NULL,
            failed INTEGER NOT NULL
        ) STRICT
        """
    /// More rows than this are not read: there are a handful of checks.
    static let maxRows = 64

    static func load(_ store: Store) throws -> [String: CheckSchedule.Run] {
        try store.withDatabase { db in
            try db.execute(schema)
            let rows = try db.query("SELECT id, at, failed FROM supervisor_initiative_runs LIMIT \(maxRows)") { row in
                (try row.text(0), CheckSchedule.Run(at: Date(timeIntervalSince1970: row.real(1)), failed: row.int(2) != 0))
            }
            return Dictionary(rows, uniquingKeysWith: { first, _ in first })
        }
    }

    static func save(_ runs: [String: CheckSchedule.Run], to store: Store) throws {
        try store.withDatabase { db in
            try db.execute(schema)
            try db.transaction {
                for (id, run) in runs {
                    try db.execute(
                        "INSERT OR REPLACE INTO supervisor_initiative_runs (id, at, failed) VALUES (?, ?, ?)",
                        [.text(id), .real(run.at.timeIntervalSince1970), .int(run.failed ? 1 : 0)])
                }
            }
        }
    }
}

/// The initiative loop (spec §17): the checks at quiet moments, then the feeds that changed
/// go to the clients that have a project open. Checks need no API key and spend nothing.
extension SupervisorService {
    /// The state at start: the schedule continues from the runs saved before a restart.
    static func initiativeState(_ setup: InitiativeSetup?, store: Store, now: Date, log: @escaping @Sendable (String) -> Void) -> InitiativeState {
        guard let setup else { return InitiativeState(runner: nil, schedule: CheckSchedule(intervals: [:], startedAt: now)) }
        let runner = InitiativeRunner(
            checks: setup.checks, runner: setup.runner, tools: setup.tools, store: SuggestionStore(store: store), log: log)
        var saved: [String: CheckSchedule.Run] = [:]
        do {
            saved = try InitiativeRuns.load(store)
        } catch {
            log("initiative: cannot read when the checks last ran: \(error)")
        }
        return InitiativeState(runner: runner, schedule: runner.schedule(startedAt: now, lastRuns: saved))
    }

    /// One tick: the check due next (if the Studio's state allows it), then a push of every
    /// subscribed project's feed that changed. A tick while another runs does nothing.
    func initiativeTick() async {
        guard let runner = initiative.runner, !initiative.ticking else { return }
        initiative.ticking = true
        let isQuiet = await app.quiet()
        var schedule = initiative.schedule
        _ = await runner.runDue(&schedule, now: clock(), isQuiet: isQuiet)
        if schedule != initiative.schedule {
            initiative.schedule = schedule
            do {
                try InitiativeRuns.save(schedule.lastRuns, to: sessions)
            } catch {
                log("initiative: cannot save when the checks last ran: \(error)")
            }
        }
        initiative.ticking = false
        pushChangedFeeds()
    }

    /// Sends the project state to each project's subscribers whose feed is not the one they
    /// were last sent.
    func pushChangedFeeds() {
        let open = Set(subscribers.filter { !$0.value.isEmpty }.keys)
        initiative.sentFeeds = initiative.sentFeeds.filter { open.contains($0.key) }
        for path in open.sorted() where suggestions(projectPath: path).items != initiative.sentFeeds[path] {
            guard let state = try? state(of: path) else { continue }
            broadcast(.projectState(state), to: path)
        }
    }

    /// The feed: a project's items (its ideas among them) when `projectPath` is given, else
    /// everything. Urgent first, then soon, then the oldest; at most `SuggestionStore.maxShown`,
    /// with the count of the rest. Every title and detail is cleaned and bounded. An
    /// unreadable store gives an empty feed (logged).
    func suggestions(projectPath: String?) -> (items: [Suggestion], more: Int) {
        let feed = SuggestionStore(store: sessions)
        do {
            let checked = try feed.visible(now: clock(), projectPath: projectPath)
            let merged = (checked.items + (try ideaSuggestions(projectPath: projectPath, feed: feed)))
                .map(Self.cleaned).sorted(by: Self.feedOrder)
            let shown = Array(merged.prefix(SuggestionStore.maxShown))
            return (shown, checked.more + merged.count - shown.count)
        } catch {
            log("supervisor: cannot read the suggestions: \(error)")
            return ([], 0)
        }
    }

    /// The new ideas of the project (or of every project), unless muted, as feed items.
    private func ideaSuggestions(projectPath: String?, feed: SuggestionStore) throws -> [Suggestion] {
        let mutes = try feed.rawMutes().filter { $0.kind == Suggestion.Kind.idea.rawValue }
        guard !mutes.contains(where: { $0.subject == nil }) else { return [] }
        let muted = Set(mutes.compactMap(\.subject))
        let ideas = try projectPath.map { try ledger.openIdeas(projectPath: $0) } ?? newIdeasOfEveryProject()
        return ideas.filter { $0.status == .new && !muted.contains($0.id.uuidString) }
            .prefix(SuggestionStore.maxShown).map(Self.suggestion)
    }

    /// The newest new ideas of every project, at most `SuggestionStore.maxShown`.
    private func newIdeasOfEveryProject() throws -> [SupervisorIdea] {
        let ids = try sessions.withDatabase { db in
            try db.query(
                "SELECT id FROM supervisor_ideas WHERE status = 'new' ORDER BY created_at DESC, rowid DESC LIMIT ?",
                [.int(Int64(SuggestionStore.maxShown))]) { try $0.text(0) }
        }
        return try ids.compactMap(UUID.init(uuidString:)).compactMap { try ledger.idea(id: $0) }
    }

    static func suggestion(_ idea: SupervisorIdea) -> Suggestion {
        let subject = idea.id.uuidString
        return Suggestion(
            id: Suggestion.id(kind: .idea, subject: subject), kind: .idea, subject: subject, projectPath: idea.projectPath,
            title: idea.title, detail: idea.rationale, urgency: .info, facts: subject, action: .openIdea(idea.id),
            firstSeen: idea.createdAt)
    }

    /// The item with its title and detail as one clean line each (escape sequences, control,
    /// bidi and hidden characters removed), within the store's byte limits.
    static func cleaned(_ item: Suggestion) -> Suggestion {
        func line(_ text: String, _ maxBytes: Int) -> String {
            SupervisorText.bounded(TextSanitizer.plain(text, maxLength: maxBytes), maxBytes: maxBytes)
        }
        return Suggestion(
            id: item.id, kind: item.kind, subject: item.subject, projectPath: item.projectPath,
            title: line(item.title, SuggestionStore.maxTitleBytes), detail: line(item.detail, SuggestionStore.maxDetailBytes),
            urgency: item.urgency, facts: item.facts, action: item.action, firstSeen: item.firstSeen)
    }

    /// Urgent, then soon, then the oldest; ties by id.
    static func feedOrder(_ lhs: Suggestion, _ rhs: Suggestion) -> Bool {
        if lhs.urgency != rhs.urgency { return lhs.urgency > rhs.urgency }
        return (lhs.firstSeen, lhs.id) < (rhs.firstSeen, rhs.id)
    }

    // MARK: - Test hooks

    /// How many projects' feeds the service remembers sending.
    var sentFeedCount: Int { initiative.sentFeeds.count }
}
