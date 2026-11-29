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

    /// Starts the scheduled ideas run of the due project that has waited longest, and returns
    /// its path; none when no project is due. Nothing starts with scheduled ideas switched off
    /// (`SupervisorConfig.scheduledIdeas`), without a usable key, with the supervisor off,
    /// past the warning threshold, at the daily ceiling, while another scheduled run is in
    /// flight, or for a project the supervisor is busy with or whose ideas the user muted or
    /// snoozed (`ideasPaused`). The caller (`initiativeTick`) calls it only at quiet moments.
    func runScheduledIdeasIfDue() async -> [String] {
        guard config.scheduledIdeas else { return [] }
        if case .refuse = BudgetPolicy.admit(await budgetInputs(), origin: .scheduled, reservationUSD: 0) { return [] }
        let now = clock()
        let candidates: [ScheduledIdeasPolicy.Project]
        let spent: Double
        do {
            guard try !ledger.scheduledRunInFlight() else { return [] }
            spent = try ledger.scheduledSpend(since: calendar.startOfDay(for: now))
            guard ScheduledIdeasPolicy.hasRoom(spentTodayUSD: spent) else { return [] }
            candidates = try await scheduledCandidates(now: now)
        } catch {
            log("supervisor: scheduled ideas cannot read their records: \(error)")
            return []
        }
        let listed = await listedProjects()
        for path in ScheduledIdeasPolicy.due(candidates, spentTodayUSD: spent, now: now) {
            // A due project has a HEAD (`ScheduledIdeasPolicy`).
            guard let project = listed.first(where: { $0.path == path }),
                  let head = candidates.first(where: { $0.path == path })?.head,
                  await refusal(path: path, origin: .scheduled) == nil
            else { continue }
            // From here to the launch nothing suspends.
            return startScheduled(project, head: head)
        }
        return []
    }

    /// The listed projects that are not busy, whose ideas are not muted or snoozed and that had
    /// no ideas run in the last day, with what the policy needs. Only those are read with git.
    private func scheduledCandidates(now: Date) async throws -> [ScheduledIdeasPolicy.Project] {
        let activity = sessionActivity()
        var candidates: [ScheduledIdeasPolicy.Project] = []
        for project in await listedProjects().prefix(Self.maxScheduledProjects) where !busy.contains(project.path) {
            let lastRun = try ledger.lastIdeasRun(projectPath: project.path)
            guard !ScheduledIdeasPolicy.ranRecently(lastRun, now: now),
                  try !ideasPaused(projectPath: project.path, now: now)
            else { continue }
            let lastHead = try ledger.lastIdeasHead(projectPath: project.path)
            let (head, committed) = await headAndCommitTime(project.path)
            let latest = [activity[project.path], committed].compactMap { $0 }.max()
            candidates.append(ScheduledIdeasPolicy.Project(
                path: project.path, head: head, lastIdeasHead: lastHead, lastIdeasAt: lastRun, lastActivity: latest))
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

    /// Launches the run (re-checking that no scheduled run started meanwhile) and records the
    /// HEAD it saw. Synchronous: called right after `refusal` admitted it.
    private func startScheduled(_ project: ProjectInfo, head: String) -> [String] {
        guard (try? ledger.scheduledRunInFlight()) == false,
              launch(.ideas, project: project, origin: .scheduled, client: nil).isEmpty
        else { return [] }
        do {
            try ledger.recordIdeasHead(head, projectPath: project.path, at: clock())
        } catch {
            log("supervisor: cannot record the HEAD of a scheduled ideas run: \(error)")
        }
        return [project.path]
    }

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
