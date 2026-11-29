import Foundation
import MCProtocol

/// Scheduled ideas (spec §17.2, ruling R39): the initiative loop asks, at quiet moments,
/// whether a listed project is due for ideas (`ScheduledIdeasPolicy`), and starts one
/// scheduled ideas run (Haiku, $0.30 cap, at most 3 ideas). Its ideas reach the feed like any
/// other; nothing acts on them without the user's click.
extension SupervisorService {
    /// The most listed projects read per call.
    static let maxScheduledProjects = 512
    /// The one git read per project: its HEAD and when that commit was made.
    static let scheduledProbe = ["log", "-n", "1", "--no-color", "--format=%H %ct"]
    /// Bytes of that read's output looked at.
    static let maxProbeBytes = 256
    /// The latest commit time read as a time at all (about the year 36 800).
    static let maxCommitSeconds: Int64 = 1 << 40

    /// One project the policy is asked about, with what starting it needs.
    struct ScheduledCandidate: Sendable {
        let project: ProjectInfo
        let facts: ScheduledIdeasPolicy.Project
    }

    /// Starts the scheduled ideas run of the due project that has waited longest, and returns
    /// its path; none when no project is due. Nothing starts with scheduled ideas switched off
    /// (`SupervisorConfig.scheduledIdeas`), without a usable key, with the supervisor off,
    /// past the warning threshold, at the daily ceiling, while another scheduled run is in
    /// flight (or stuck: `stuckScheduledRun`), or for a project the supervisor is busy with or
    /// whose ideas the user muted or snoozed (`ideasPaused`). The caller (`initiativeTick`)
    /// calls it only at quiet moments.
    func runScheduledIdeasIfDue() async -> [String] {
        guard config.scheduledIdeas else { return [] }
        if case .refuse = BudgetPolicy.admit(await budgetInputs(), origin: .scheduled, reservationUSD: 0) { return [] }
        let now = clock()
        let candidates: [ScheduledCandidate]
        let spent: Double
        do {
            guard try ledger.scheduledRunsInFlight().isEmpty else { return [] }
            spent = try ledger.scheduledSpend(since: calendar.startOfDay(for: now))
            guard ScheduledIdeasPolicy.hasRoom(spentTodayUSD: spent) else { return [] }
            candidates = try await scheduledCandidates(now: now)
        } catch {
            log("supervisor: scheduled ideas cannot read their records: \(error)")
            return []
        }
        let byPath = Dictionary(candidates.map { ($0.project.path, $0) }, uniquingKeysWith: { first, _ in first })
        for path in ScheduledIdeasPolicy.due(candidates.map(\.facts), spentTodayUSD: spent, now: now) {
            guard let candidate = byPath[path], await refusal(path: path, origin: .scheduled) == nil else { continue }
            // From here to the launch nothing suspends.
            return startScheduled(candidate.project)
        }
        return []
    }

    /// The listed projects that are not busy, whose ideas are not muted or snoozed, that had
    /// no ideas run in the last day and that are not waiting for their next look, with what
    /// the policy needs. Only those are read with git; one read and found not due waits
    /// `lookAgainAfter` for the next.
    private func scheduledCandidates(now: Date) async throws -> [ScheduledCandidate] {
        let activity = sessionActivity()
        let listed = Array(await listedProjects().prefix(Self.maxScheduledProjects))
        let paths = Set(listed.map(\.path))
        initiative.nextLook = initiative.nextLook.filter { paths.contains($0.key) }
        var candidates: [ScheduledCandidate] = []
        for project in listed where !busy.contains(project.path) && (initiative.nextLook[project.path] ?? .distantPast) <= now {
            let lastRun = try ledger.lastIdeasRun(projectPath: project.path)
            guard !ScheduledIdeasPolicy.ranRecently(lastRun, now: now),
                  try !ideasPaused(projectPath: project.path, now: now)
            else { continue }
            let lastHead = try ledger.lastIdeasHead(projectPath: project.path)
            let (head, committed) = await headAndCommitTime(project.path)
            // A time after now is unknown.
            let latest = [activity[project.path], committed].compactMap { $0 }.filter { $0 <= now }.max()
            let facts = ScheduledIdeasPolicy.Project(
                path: project.path, head: head, lastIdeasHead: lastHead, lastIdeasAt: lastRun, lastActivity: latest)
            if !ScheduledIdeasPolicy.isDue(facts, now: now) {
                initiative.nextLook[project.path] = now.addingTimeInterval(ScheduledIdeasPolicy.lookAgainAfter)
            }
            candidates.append(ScheduledCandidate(project: project, facts: facts))
        }
        return candidates
    }

    /// Whether the feed's state says no ideas for the project now (`SuggestionStore`): ideas
    /// muted as a kind, an `idea` mute whose subject is the project's exact path, or an
    /// `idea` item of the project snoozed past `now`. A muted or snoozed project spends nothing.
    func ideasPaused(projectPath: String, now: Date) throws -> Bool {
        let kind = SQLValue.text(Suggestion.Kind.idea.rawValue)
        return try sessions.withDatabase { db in
            try db.query(
                """
                SELECT EXISTS (SELECT 1 FROM supervisor_suggestion_mutes WHERE kind = ? AND subject IN ('', ?))
                    OR EXISTS (SELECT 1 FROM supervisor_suggestions WHERE kind = ? AND project_path = ? AND snoozed_until > ?)
                """,
                [kind, .text(projectPath), kind, .text(projectPath), .real(now.timeIntervalSince1970)]
            ) { $0.int(0) }[0] != 0
        }
    }

    /// Launches the run after checking again, from the live state, everything that could have
    /// changed while the candidates were read: the switch, a scheduled run in flight, a mute or
    /// snooze, and an ideas run of the project. Synchronous: called right after `refusal`
    /// admitted it. The HEAD is recorded when the run stores its ideas, not here.
    private func startScheduled(_ project: ProjectInfo) -> [String] {
        let now = clock()
        guard config.scheduledIdeas, (try? ledger.scheduledRunsInFlight().isEmpty) == true,
              (try? ideasPaused(projectPath: project.path, now: now)) == false,
              (try? ScheduledIdeasPolicy.ranRecently(ledger.lastIdeasRun(projectPath: project.path), now: now)) == false,
              launch(.ideas, project: project, origin: .scheduled, client: nil).isEmpty
        else { return [] }
        return [project.path]
    }

    /// Whether the ledger holds a scheduled run as `running` that no task of this host runs:
    /// its end could not be written. Scheduled ideas then stay stopped until the next start
    /// settles it (`abandonInFlight`); the budget's reason says so.
    func stuckScheduledRun() -> Bool {
        guard let inFlight = try? ledger.scheduledRunsInFlight() else { return false }
        let live = Set(runs.keys.map(\.uuidString))
        return inFlight.contains { !live.contains($0) }
    }

    /// The budget's reason while a scheduled run is stuck.
    static let stuckScheduledReason =
        "Scheduled ideas are paused: a scheduled run did not finish cleanly. Restarting Octopod clears it."

    /// Each project's latest session activity, by its exact path. None when the sessions
    /// cannot be read (then no project reads as active through its sessions).
    private func sessionActivity() -> [String: Date] {
        let all = (try? sessions.sessions()) ?? []
        return all.reduce(into: [:]) { latest, session in
            latest[session.projectPath] = max(latest[session.projectPath] ?? .distantPast, session.lastActivity)
        }
    }

    /// The project's HEAD and its commit time, read with the hardened git; both nil when git
    /// fails or prints anything but one full object id and one time.
    private func headAndCommitTime(_ path: String) async -> (head: String?, committed: Date?) {
        let git = HardenedGit(runner: gatherer.runner, git: GitTools.located.git)
        guard let result = try? await git.run(Self.scheduledProbe, in: path), result.status == 0 else { return (nil, nil) }
        let fields = String(decoding: result.stdout.prefix(Self.maxProbeBytes), as: UTF8.self).split(whereSeparator: \.isWhitespace)
        guard fields.count == 2, let head = ProjectContextGatherer.sha(String(fields[0])),
              let seconds = Int64(fields[1]), (0...Self.maxCommitSeconds).contains(seconds)
        else { return (nil, nil) }
        return (head, Date(timeIntervalSince1970: TimeInterval(seconds)))
    }
}
