import Foundation
import MCProtocol
import Synchronization

/// How the service runs its initiative checks (spec §17, ruling R42): which checks, the
/// runner and tool locator they use, how its loop waits between ticks, and the process
/// groups quitting ends.
struct InitiativeSetup: Sendable {
    /// The app's loop ticks this often.
    static let tickInterval: Duration = .seconds(300)

    var checks: [any InitiativeCheck]
    var runner: any ProcessRunning
    var tools: ToolLocator
    /// Waits until the next tick; returns early when the loop is cancelled.
    var sleep: @Sendable () async -> Void
    var groups = ProcessGroups()

    /// The app's checks. Each runs in `folder` (made empty, mode 0700) with the fixed
    /// `CheckEnvironment`, in its own process group, within `CheckLimits` (`softwareupdate`:
    /// 180 s). The environment check reads what `sources` names. Nil, logged, when the folder
    /// cannot be made ready: then nothing runs.
    static func standard(
        app: SupervisorAppAccess, folder: URL, sources: EnvironmentSources = .none, home: String = NSHomeDirectory(),
        user: String = NSUserName(),
        temporary: String = NSTemporaryDirectory(), host: [String: String] = ProcessInfo.processInfo.environment,
        log: (String) -> Void
    ) -> InitiativeSetup? {
        do {
            try CheckEnvironment.prepare(folder)
        } catch {
            log("initiative: the checks' folder cannot be used, so no check runs: \(error)")
            return nil
        }
        let groups = ProcessGroups()
        let environment = CheckEnvironment.fixed(home: home, user: user, temporary: temporary, host: host)
        func runner(_ timeout: Duration) -> CheckProcessRunner {
            CheckProcessRunner(
                directory: folder, environment: environment, timeout: timeout, outputLimit: CheckLimits.outputLimit,
                groups: groups)
        }
        return InitiativeSetup(
            checks: standardChecks(app: app, macOSRunner: runner(.seconds(MacOSUpdateCheck.timeout)), sources: sources),
            runner: runner(CheckLimits.timeout), tools: ToolLocator(), sleep: { try? await Task.sleep(for: tickInterval) },
            groups: groups)
    }

    /// The package checks, then macOS updates, disk pressure, clean-up to review, the agents'
    /// CLIs and the environment.
    static func standardChecks(
        app: SupervisorAppAccess, macOSRunner: any ProcessRunning, sources: EnvironmentSources = .none
    ) -> [any InitiativeCheck] {
        [BrewCheck(), NpmCheck(), PnpmCheck(), PipCheck(), MacOSUpdateInitiative(runner: macOSRunner),
         DiskPressureInitiative(volume: app.volume), CleanupReviewInitiative(report: app.housekeepingReport),
         AgentCliInitiative(agents: app.agents),
         EnvironmentInitiative(sources: sources, agents: app.agents, sessionState: app.sessionState)]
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
    /// When scheduled ideas next read each project with git (`SupervisorService+Scheduled`).
    var nextLook: [String: Date] = [:]
}

/// The loop's task and the checks' process groups, kept outside the actor's isolation so
/// `init` can store them and `deinit` and `stopInitiative()` can end them.
final class InitiativeLoop: Sendable {
    private let task = Mutex<Task<Void, Never>?>(nil)
    let groups: ProcessGroups

    init(groups: ProcessGroups) {
        self.groups = groups
    }

    func start(_ body: @escaping @Sendable () async -> Void) {
        task.withLock { $0 = Task(priority: .utility, operation: body) }
    }

    /// Cancels the loop and kills every check process still running.
    func stop() {
        task.withLock { $0?.cancel() }
        groups.killAll()
    }

    /// Waits until the loop has ended.
    func ended() async {
        await task.withLock { $0 }?.value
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

    /// The saved runs, by id order, at most `maxRows`.
    static func load(_ store: Store) throws -> [String: CheckSchedule.Run] {
        try store.withDatabase { db in
            try db.execute(schema)
            let rows = try db.query("SELECT id, at, failed FROM supervisor_initiative_runs ORDER BY id LIMIT \(maxRows)") { row in
                (try row.text(0), CheckSchedule.Run(at: Date(timeIntervalSince1970: row.real(1)), failed: row.int(2) != 0))
            }
            return Dictionary(rows, uniquingKeysWith: { first, _ in first })
        }
    }

    /// Replaces the saved runs with `runs`: a check that no longer exists is forgotten.
    static func save(_ runs: [String: CheckSchedule.Run], to store: Store) throws {
        try store.withDatabase { db in
            try db.execute(schema)
            try db.transaction {
                try db.execute("DELETE FROM supervisor_initiative_runs")
                for (id, run) in runs {
                    try db.execute(
                        "INSERT INTO supervisor_initiative_runs (id, at, failed) VALUES (?, ?, ?)",
                        [.text(id), .real(run.at.timeIntervalSince1970), .int(run.failed ? 1 : 0)])
                }
            }
        }
    }
}
